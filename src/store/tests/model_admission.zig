const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const action_domain = @import("../domain/action.zig");
const historical_domain = @import("../domain/historical.zig");
const model_admission_domain = @import("../domain/model_admission.zig");
const model_settlement_domain = @import("../domain/model_settlement.zig");
const store_testing = @import("../testing.zig");
const change_ring = @import("../../change_ring.zig");
const session_facts = @import("../domain/session_facts.zig");
const ready_set = @import("../../ready_set.zig");
const retry_policy = @import("../../retry_policy.zig");
const tool_defs = @import("../../tools.zig");
const history_import_domain = @import("../domain/history_import.zig");
const readiness_domain = @import("../domain/readiness.zig");
const reads_domain = @import("../domain/reads.zig");
const ActionAttemptBinding = action_domain.ActionAttemptBinding;
const ActionSettlement = action_domain.ActionSettlement;
const ActiveOperationFilter = action_domain.ActiveOperationFilter;
const AttemptBinding = store_core.AttemptBinding;
const Session = protocol.Bounded(protocol.max_session_bytes);
const Faults = store_core.Faults;
const HistoricalSettings = historical_domain.HistoricalSettings;
const TestingPage = store_testing.TestingPage;
const ModelAdmissionKind = model_admission_domain.ModelAdmissionKind;
const ModelFailure = model_settlement_domain.ModelFailure;
const ModelOperationKind = historical_domain.ModelOperationKind;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const settleCompactionForTesting = store_testing.settleCompactionForTesting;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCall = shared_fixtures.TestingCall;
const TestingHistoryCursor = shared_fixtures.TestingHistoryCursor;
const TwinRounds = shared_fixtures.TwinRounds;
const ViewRounds = shared_fixtures.ViewRounds;
const completeSessionStop = shared_fixtures.completeSessionStop;
const configureTestSessionAsk = shared_fixtures.configureTestSessionAsk;
const denyForTesting = shared_fixtures.denyForTesting;
const failed_purpose_operations_sql = shared_fixtures.failed_purpose_operations_sql;
const renderTestingEntry = shared_fixtures.renderTestingEntry;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const settleCallsForTestingWithFaults = shared_fixtures.settleCallsForTestingWithFaults;
const settleTwoActionsForTesting = shared_fixtures.settleTwoActionsForTesting;
const expectActivityOutcome = shared_fixtures.expectActivityOutcome;
const testingBytesContent = shared_fixtures.testingBytesContent;
const testingHostToolRecords = shared_fixtures.testingHostToolRecords;

test "a quota reset is read from a saved record and never fences" {
    try store_testing.forEachEngine(struct {
        fn run(store_case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(store_case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            for ([_]struct { code: []const u8, diagnostic: ?[]const u8, resets_at: ?u64 }{
                .{ .code = "provider_quota", .diagnostic = "{\"refusal\":\"quota\",\"resets_at\":null}", .resets_at = null },
                .{ .code = "provider_plan", .diagnostic = "{\"refusal\":\"plan\",\"resets_at\":42}", .resets_at = 42 },
                .{ .code = "provider_quota", .diagnostic = null, .resets_at = null },
                .{ .code = "provider_quota", .diagnostic = "{\"refusal\":\"quota\",\"resets_at\":4x}", .resets_at = null },
                .{ .code = "provider_quota", .diagnostic = "{\"refusal\":\"plan\",\"resets_at\":42}", .resets_at = null },
                .{ .code = "provider_http_403", .diagnostic = "{\"refusal\":\"quota\",\"resets_at\":42}", .resets_at = null },
            }, 0..) |case, index| {
                var key_buffer: [32]u8 = undefined;
                const key = try std.fmt.bufPrint(&key_buffer, "quota-{d}", .{index});
                var message_buffer: [32]u8 = undefined;
                const message = try std.fmt.bufPrint(&message_buffer, "quota-message-{d}", .{index});
                const session = try configureTestSession(&storage, key);
                try submitTestMessage(&storage, &tmp, message, message, session.slice(), "q");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const failure: ModelFailure = if (case.diagnostic) |detail| .{ .rejected = .{ .code = case.code, .diagnostic = detail, .request_id = .{}, .report = .empty } } else .{ .uncorrelated = case.code };
                try storage.settleModelAttemptFailure(binding, failure, .ordinary, .{});
                var request: protocol.ActivityPage = .{};
                try request.session.set(session.slice());
                const failed = (try store_core.activityPageForTesting(&storage, request)).work.work.state.failed;
                try std.testing.expectEqualStrings(case.code, failed.code.slice());
                try std.testing.expectEqual(case.resets_at, failed.resets_at);
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "kind-specific admission selects a tool continuation despite fresh input and rolls back atomically" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const allocated_session_0 = try configureTestSessionAsk(&storage, "peer-config");
            const allocated_session_1 = try configureTestSessionAsk(&storage, "fresh-config");
            try submitTestMessage(&storage, &tmp, "peer-input", "peer-input", allocated_session_0.slice(), "start");
            const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            const calls = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            try settleCallsForTesting(&storage, &tmp, first, "peer-output", &calls);
            try submitTestMessage(&storage, &tmp, "fresh-input", "fresh-input", allocated_session_1.slice(), "competing input");

            try std.testing.expectError(error.InjectedAttemptCommitFailure, storage.admitModelAttempt(.tool_continuation, .{ .attempt_before_commit = true }));
            try std.testing.expectError(error.StoreFenced, storage.admitModelAttempt(.tool_continuation, .{}));
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            const continued = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
            try std.testing.expectEqual(first.turn_id, continued.turn_id);
            try std.testing.expectEqual(first.operation_id + 1, continued.operation_id);
            try std.testing.expect((try storage.admitModelAttempt(.tool_continuation, .{})) == null);
            const fresh = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try std.testing.expect(fresh.turn_id != first.turn_id);
            try std.testing.expect((try storage.admitModelAttempt(.message, .{})) == null);
        }
    }.run);
}

test "tool continuation selection leaves a ready Turn with queued input to message selection" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const calls = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            const queued_session = try configureTestSessionAsk(&storage, "queued-config");
            const ready_session = try configureTestSessionAsk(&storage, "ready-config");
            try submitTestMessage(&storage, &tmp, "queued-start", "queued-start", queued_session.slice(), "start");
            const queued = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, queued, "queued-output", &calls);
            try submitTestMessage(&storage, &tmp, "ready-start", "ready-start", ready_session.slice(), "start");
            const ready = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, ready, "ready-output", &calls);
            try submitTestMessage(&storage, &tmp, "queued-input", "queued-input", queued_session.slice(), "more");

            const continued = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
            try std.testing.expectEqual(ready.turn_id, continued.turn_id);
            try std.testing.expect((try storage.admitModelAttempt(.tool_continuation, .{})) == null);
            const joined = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try std.testing.expectEqual(queued.turn_id, joined.turn_id);
            try std.testing.expect((try storage.admitModelAttempt(.message, .{})) == null);
        }
    }.run);
}

test "continuations are admitted in the order surveys found them ready, and by Store key when found together or after a rebuild" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ true, false }) |survey_between| try admitInOrder(case, survey_between);
        }

        fn admitInOrder(case: *store_testing.Case, survey_between: bool) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const calls = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            const lower_session = try configureTestSessionAsk(&storage, "lower-config");
            const higher_session = try configureTestSessionAsk(&storage, "higher-config");
            try submitTestMessage(&storage, &tmp, "lower-start", "lower-start", lower_session.slice(), "start");
            const lower = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try submitTestMessage(&storage, &tmp, "higher-start", "higher-start", higher_session.slice(), "start");
            const higher = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try std.testing.expect(lower.operation_id < higher.operation_id);

            try settleCallsForTesting(&storage, &tmp, higher, "higher-output", &calls);
            if (survey_between) _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
            try settleCallsForTesting(&storage, &tmp, lower, "lower-output", &calls);
            _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });

            const first = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
            const second = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
            try std.testing.expect((try storage.admitModelAttempt(.tool_continuation, .{})) == null);
            const order = [2]u64{ first.turn_id, second.turn_id };
            const by_key = [2]u64{ lower.turn_id, higher.turn_id };
            const by_arrival = [2]u64{ higher.turn_id, lower.turn_id };
            if (!survey_between) return std.testing.expectEqual(by_key, order);
            if (!case.rerun) return std.testing.expectEqual(by_arrival, order);
            if (!std.meta.eql(order, by_key)) try std.testing.expectEqual(by_arrival, order);
        }
    }.run);
}

test "each transition that lets a Turn continue without input makes it selectable" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const Path = enum { rejected, denied, settled, indeterminate, overflow };
            for (std.enums.values(Path)) |path| {
                var name_buffer: [32]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buffer, "continue-{s}", .{@tagName(path)});
                var config_buffer: [40]u8 = undefined;
                const config = try std.fmt.bufPrint(&config_buffer, "{s}-config", .{name});
                const session = if (path == .overflow) try configureTestSession(&storage, config) else try configureTestSessionAsk(&storage, config);
                try submitTestMessage(&storage, &tmp, name, name, session.slice(), "start");
                const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                switch (path) {
                    .rejected => {
                        const calls = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
                        try settleCallsForTesting(&storage, &tmp, first, config, &calls);
                    },
                    .denied, .settled, .indeterminate => {
                        try settleTwoActionsForTesting(&storage, &tmp, first, config);
                        const last_action = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation", .{});
                        var key_buffer: [48]u8 = undefined;
                        try denyForTesting(&storage, session.slice(), try std.fmt.bufPrint(&key_buffer, "{s}-deny-first", .{name}), last_action - 1);
                        try std.testing.expect((try storage.admitModelAttempt(.tool_continuation, .{})) == null);
                        switch (path) {
                            .denied => try denyForTesting(&storage, session.slice(), try std.fmt.bufPrint(&key_buffer, "{s}-deny-last", .{name}), last_action),
                            else => {
                                var allow: protocol.PermissionDecisionCommand = .{ .action_id = last_action, .decision = .allow_once };
                                try allow.key.set(try std.fmt.bufPrint(&key_buffer, "{s}-allow", .{name}));
                                try allow.session.set(session.slice());
                                try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
                                const action = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
                                try std.testing.expect((try storage.admitModelAttempt(.tool_continuation, .{})) == null);
                                if (path == .settled) {
                                    try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try storage.settleActionAttempt(action, .succeeded, "Bash succeeded.", .{})).outcome);
                                } else {
                                    try std.testing.expect(try storage.recoverOneUncertainAction(ActiveOperationFilter.empty()));
                                }
                            },
                        }
                    },
                    .overflow => try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "overflow" }, .context_overflow, .{}),
                }
                const continued = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
                try std.testing.expectEqual(first.turn_id, continued.turn_id);
                try std.testing.expect((try storage.admitModelAttempt(.tool_continuation, .{})) == null);
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

fn expectNoModelWork(storage: *Store) !void {
    const work = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
    try std.testing.expect(!work.message and !work.tool_continuation);
    try std.testing.expect(!storage.isFenced());
}

test "the dispatch work read leaves out a Session holding a continuation for a Turn waiting on its tool results" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "premature-config");
            try submitTestMessage(&storage, &tmp, "premature", "premature", session.slice(), "propose");
            const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, binding, "premature-config");
            try submitTestMessage(&storage, &tmp, "premature-input", "premature-input", session.slice(), "more");
            try store_testing.exec(&storage, "UPDATE session_state SET turn_continues=1 WHERE open_turn_id<>0", .{});
            try std.testing.expect(!storage.isFenced());
            try expectNoModelWork(&storage);
        }
    }.run);
}

test "a survey leaves out a Session a commit wrote when its open Turn's facts disagree" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            inline for (.{
                "UPDATE session_state SET turn_continues=1 WHERE session_ref=?1",
                "UPDATE model_output_item SET item_kind=1," ++ store_testing.unwritten_call_set ++ " WHERE session_ref=?1 AND item_kind=3",
            }) |edit| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSessionAsk(&storage, "written-config");
                try submitTestMessage(&storage, &tmp, "written", "written", session.slice(), "propose");
                const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                try settleTwoActionsForTesting(&storage, &tmp, binding, "written-calls");
                _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
                try store_testing.withoutForeignKeys(&storage, edit, .{session.slice()});
                storage.testingLane().hand_edits.left(store_testing.engineOf(storage.testingLane()).totalChanges());
                session_facts.HeadOracle.damaged = session.slice()[0..@sizeOf(change_ring.Id)].*;
                defer session_facts.HeadOracle.damaged = null;
                try submitTestMessage(&storage, &tmp, "written-more", "written-more", session.slice(), "more");
                try expectNoModelWork(&storage);
            }
        }
    }.run);
}

test "production turn preserves skipped continuation preference through actual Store admissions" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const turn = @import("../../execution_turn.zig");
            const Context = struct {
                storage: *Store,
                preparation_open: bool = true,
                model: ?AttemptBinding = null,
                action: ?ActionAttemptBinding = null,
                faults: Faults = .{},

                pub fn startClass(_: *@This(), _: void, _: turn.HomeTurns.Class) !bool {
                    return false;
                }

                pub fn startAdmission(self: *@This(), _: void, kind: turn.Kind, _: ?u64) !bool {
                    if (kind != .bash and !self.preparation_open) return false;
                    try self.pick(kind);
                    return self.action != null or self.model != null;
                }

                fn pick(self: *@This(), kind: turn.Kind) !void {
                    if (kind == .bash) {
                        var action = try self.storage.admitNextActionAttempt(.fromFree(1, false), 1000, self.faults) orelse return;
                        self.action = try action.permit.consume();
                        return;
                    }
                    var selected = (switch (kind) {
                        .retry => try self.storage.tryAdmitNextModelRetry(.empty(), self.faults, null),
                        .message => try self.storage.admitModelAttempt(.message, self.faults),
                        .tool_continuation => try self.storage.admitModelAttempt(.tool_continuation, self.faults),
                        .bash => unreachable,
                    }) orelse return;
                    self.model = try selected.permit.consume();
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const allocated_session_0 = try configureTestSession(&storage, "peer-config");
            const allocated_session_1 = try configureTestSession(&storage, "sender-config");
            const allocated_session_2 = try configureTestSession(&storage, "fresh-config");
            try submitTestMessage(&storage, &tmp, "peer-message", "peer-message", allocated_session_0.slice(), "start");
            const peer = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            const unknown = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            try settleCallsForTesting(&storage, &tmp, peer, "peer-result", &unknown);
            try submitTestMessage(&storage, &tmp, "sender-message", "sender-message", allocated_session_1.slice(), "send");
            try submitTestMessage(&storage, &tmp, "fresh-message", "fresh-message", allocated_session_2.slice(), "compete");
            var state: turn.HomeTurns = .{};
            var context = Context{ .storage = &storage, .faults = .{ .attempt_before_commit = true } };
            try std.testing.expectError(error.InjectedAttemptCommitFailure, state.start(&context, {}, null));
            try std.testing.expect(context.model == null and context.action == null);
            try std.testing.expect(storage.isFenced());
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            context.faults = .{};
            _ = try state.start(&context, {}, null);
            const sender = context.model.?;
            try std.testing.expect(sender.turn_id != peer.turn_id);
            const bash_calls = [_]TestingCall{.{ .item_id = "bash-item", .name = "bash", .encoded_call_id = "bash-call", .decoded_call_id = "bash-call", .encoded_arguments = "{\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}" }};
            try settleCallsForTesting(&storage, &tmp, sender, "sender-result", &bash_calls);
            context.model = null;
            context.preparation_open = false;
            _ = try state.start(&context, {}, null);
            try std.testing.expectEqual(sender.operation_id, context.action.?.parent_operation_id);
            _ = try storage.settleActionAttempt(context.action.?, .succeeded, "sent", .{});
            context.action = null;
            context.preparation_open = true;
            _ = try state.start(&context, {}, null);
            try std.testing.expectEqual(peer.turn_id, context.model.?.turn_id);
            try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "fresh-message")).kind.message.?.queue.?.state == .queued);

            var sustained_tmp = std.testing.tmpDir(.{});
            defer sustained_tmp.cleanup();
            var sustained: Store = undefined;
            try store_testing.testingStore(case, &sustained, &sustained_tmp, std.testing.io);
            defer sustained.close() catch unreachable;
            var bindings: [3]AttemptBinding = undefined;
            for ([_][]const u8{ "continuing", "retrying", "sending" }, 0..) |reference, index| {
                var config_key_buffer: [64]u8 = undefined;
                const config_key = try std.fmt.bufPrint(&config_key_buffer, "{s}-config", .{reference});
                const session = try configureTestSession(&sustained, config_key);
                try submitTestMessage(&sustained, &sustained_tmp, reference, reference, session.slice(), "start");
                bindings[index] = (try sustained.admitModelAttempt(.message, .{})).?.permit.binding;
            }
            try settleCallsForTesting(&sustained, &sustained_tmp, bindings[0], "continued-result", &unknown);
            try sustained.settleModelAttemptFailure(bindings[1], .{ .uncorrelated = "temporary" }, .{ .retryable = .{ .waits_ms = .{ 1, 1, 1 } } }, .{});
            try settleCallsForTesting(&sustained, &sustained_tmp, bindings[2], "sending-result", &bash_calls);
            const allocated_session_3 = try configureTestSession(&sustained, "fresh-loop-config");
            var progress = [_]usize{ 0, 0, 0, 0 };
            var sustained_state: turn.HomeTurns = .{};
            var sustained_context = Context{ .storage = &sustained };
            var fresh_number: usize = 0;
            for (0..32) |iteration| {
                var key_buffer: [64]u8 = undefined;
                const key = try std.fmt.bufPrint(&key_buffer, "fresh-loop-{d}", .{fresh_number});
                fresh_number += 1;
                try submitTestMessage(&sustained, &sustained_tmp, key, key, allocated_session_3.slice(), "more input");
                try store_testing.exec(&sustained, "UPDATE model_call SET retry_due_at_ms=1 WHERE retry_due_at_ms>0 AND resolution_code IS NULL", .{});
                sustained_context.model = null;
                sustained_context.action = null;
                _ = try sustained_state.start(&sustained_context, {}, null);
                if (sustained_context.action) |action| {
                    progress[0] += 1;
                    _ = try sustained.settleActionAttempt(action, .succeeded, "sent", .{});
                } else if (sustained_context.model) |model| {
                    if (model.operation_id == bindings[1].operation_id) {
                        progress[1] += 1;
                        try std.testing.expect(model.attempt_ordinal > 1);
                        try sustained.settleModelAttemptFailure(model, .{ .uncorrelated = "temporary" }, .{ .retryable = .{ .waits_ms = .{ 1, 1, 1 } } }, .{});
                    } else if (model.turn_id == bindings[0].turn_id or model.turn_id == bindings[2].turn_id) {
                        progress[3] += 1;
                        var name_buffer: [64]u8 = undefined;
                        const name = try std.fmt.bufPrint(&name_buffer, "continuation-{d}", .{iteration});
                        try settleCallsForTesting(&sustained, &sustained_tmp, model, name, if (model.turn_id == bindings[0].turn_id) &unknown else &bash_calls);
                    } else {
                        progress[2] += 1;
                        try sustained.settleModelAttemptFailure(model, .{ .uncorrelated = "completed-fixture" }, .ordinary, .{});
                    }
                } else return error.NoProgressUnderSustainedInput;
            }
            try std.testing.expect(progress[0] >= 2 and progress[2] >= 2 and progress[3] >= 2);
            try std.testing.expectEqual(@as(usize, 3), progress[1]);
        }
    }.run);
}

test "the dispatch work read leaves out structurally incomplete current tool calls" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const corruptions = [_]enum { action, call }{ .action, .call };
            for (corruptions, 0..) |corruption, index| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const configs = [_][]const u8{ "discovery-action-config", "discovery-call-config" };
                const messages = [_][]const u8{ "discovery-action-message", "discovery-call-message" };
                const files = [_][]const u8{ "discovery-action-file", "discovery-call-file" };
                const metadata = [_][]const u8{ "discovery-action-metadata", "discovery-call-metadata" };
                const session = try configureTestSession(&storage, configs[index]);
                const session_ref = session.slice();
                try submitTestMessage(&storage, &tmp, files[index], messages[index], session_ref, "call");
                const source = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const calls = [_]TestingCall{.{
                    .item_id = "discovery-item",
                    .name = "bash",
                    .encoded_call_id = "discovery-call",
                    .decoded_call_id = "discovery-call",
                    .encoded_arguments = "{\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
                    .decoded_arguments = "{\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}",
                }};
                try settleCallsForTesting(&storage, &tmp, source, metadata[index], &calls);
                try store_testing.withoutForeignKeys(&storage, "DELETE FROM action_operation", .{});
                if (corruption == .call) try store_testing.withoutForeignKeys(&storage, "DELETE FROM model_output_item WHERE call_ordinal IS NOT NULL", .{});
                try expectNoModelWork(&storage);
            }
        }
    }.run);
}

const WorkParity = struct {
    fn core(storage: *Store) !void {
        const work = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
        try std.testing.expectEqual((try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = false })) != null, work.core);
        try std.testing.expectEqual((try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })) != null, work.core or work.mcp);
    }

    fn model(storage: *Store, kind: ModelAdmissionKind) !?AttemptBinding {
        try core(storage);
        const work = try storage.dispatchWork(kind == .open_turn_message, .{ .free_credit = .one, .mcp_open = true });
        const admission = try storage.admitModelAttempt(kind, .{});
        try std.testing.expectEqual(admission != null, if (kind == .tool_continuation) work.tool_continuation else work.message);
        return if (admission) |found| found.permit.binding else null;
    }

    fn bash(storage: *Store) !?ActionAttemptBinding {
        try core(storage);
        const work = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
        const admission = try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{});
        try std.testing.expectEqual(admission != null, work.bash);
        return if (admission) |found| found.permit.binding else null;
    }

    fn idle(storage: *Store) !void {
        for (std.enums.values(ModelAdmissionKind)) |kind| try std.testing.expect((try model(storage, kind)) == null);
        try std.testing.expect((try bash(storage)) == null);
    }
};

test "the dispatch work read answers as each admission owner does, in every state a Turn passes through" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try WorkParity.idle(&storage);
            try std.testing.expect(!(try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true })).retry);

            const session = try configureTestSessionAsk(&storage, "parity-config");
            try submitTestMessage(&storage, &tmp, "parity-start", "parity-start", session.slice(), "start");
            try std.testing.expect((try WorkParity.model(&storage, .open_turn_message)) == null);
            try std.testing.expect((try WorkParity.model(&storage, .tool_continuation)) == null);
            const first = (try WorkParity.model(&storage, .message)).?;
            try WorkParity.idle(&storage);
            try std.testing.expect((try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true })).retry);

            try submitTestMessage(&storage, &tmp, "parity-more", "parity-more", session.slice(), "more");
            try settleTwoActionsForTesting(&storage, &tmp, first, "parity-config");
            try WorkParity.idle(&storage);
            try std.testing.expect(!(try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true })).retry);
            try std.testing.expect(!try storage.recoverOneExhaustedModelAttempt(ActiveOperationFilter.empty()));
            var scheduled: ?u64 = 0;
            try std.testing.expect((try storage.tryAdmitNextModelRetry(ActiveOperationFilter.empty(), .{}, &scheduled)) == null);
            try std.testing.expectEqual(@as(?u64, null), scheduled);
            const last_action = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation", .{});
            try denyForTesting(&storage, session.slice(), "parity-deny", last_action - 1);
            try WorkParity.idle(&storage);
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = last_action, .decision = .allow_once };
            try allow.key.set("parity-allow");
            try allow.session.set(session.slice());
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            try std.testing.expect((try WorkParity.model(&storage, .tool_continuation)) == null);
            const action = (try WorkParity.bash(&storage)).?;
            try WorkParity.idle(&storage);
            try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try storage.settleActionAttempt(action, .succeeded, "Bash succeeded.", .{})).outcome);
            try std.testing.expect((try WorkParity.bash(&storage)) == null);
            try std.testing.expect((try WorkParity.model(&storage, .tool_continuation)) == null);
            const joined = (try WorkParity.model(&storage, .open_turn_message)).?;
            try std.testing.expectEqual(first.turn_id, joined.turn_id);
            try WorkParity.idle(&storage);

            const calls = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            try settleCallsForTesting(&storage, &tmp, joined, "parity-rejected", &calls);
            try std.testing.expect((try WorkParity.model(&storage, .message)) == null);
            try std.testing.expect((try WorkParity.model(&storage, .open_turn_message)) == null);
            const continued = (try WorkParity.model(&storage, .tool_continuation)).?;
            try std.testing.expectEqual(first.turn_id, continued.turn_id);
            try WorkParity.idle(&storage);

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var command = try completeConfiguration("parity-agent", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            command.configuration.tools.state = .value;
            command.configuration.tools = try .of(&.{"message_agent"});
            const configured = try storage.configure(&command, .{});
            try std.testing.expect(configured == .accepted);
            const caller = configured.accepted.session;
            try submitTestMessage(&storage, &tmp, "parity-agent-task", "parity-agent-task", caller.slice(), "ask");
            const asking = (try WorkParity.model(&storage, .message)).?;
            const agent_calls = [_]TestingCall{.{ .item_id = "agent-item", .name = "message_agent", .encoded_call_id = "agent-call", .decoded_call_id = "agent-call", .encoded_arguments = "{\\\"id\\\":\\\"zzzzzz\\\",\\\"text\\\":\\\"hi\\\"}", .decoded_arguments = "{\"id\":\"zzzzzz\",\"text\":\"hi\"}" }};
            try settleCallsForTesting(&storage, &tmp, asking, "parity-agent-calls", &agent_calls);
            try std.testing.expect((try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true })).core);
            try WorkParity.idle(&storage);
            const call = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            try std.testing.expect(try storage.sendAgentMessage(call.binding, "zzzzzz", .{}) == .failed);
            try std.testing.expect(!(try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true })).core);
            _ = (try WorkParity.model(&storage, .tool_continuation)).?;
            try WorkParity.idle(&storage);

            const child = try configureTestSession(&storage, "parity-child");
            try store_testing.attach(&storage, caller.slice(), child.slice());
            try submitTestMessage(&storage, &tmp, "parity-child-task", "parity-child-task", child.slice(), "work");
            _ = (try WorkParity.model(&storage, .message)).?;
            var stop = try completeSessionStop("parity-stop", caller.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try WorkParity.core(&storage);
            try std.testing.expect((try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='stop'", .{})) > 0);
            try store_testing.drainPeerMail(&storage);
            try std.testing.expect((try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='stop'", .{})) == 0);
            try WorkParity.core(&storage);
        }
    }.run);
}

test "a context exhaustion stop leaves child input ready until receipt" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try configureTestSession(&storage, "owed-parent");
            var spawn: wire_request.ConfigureCommand = .{};
            try spawn.key.set("owed-child");
            spawn.configuration = try shared_fixtures.testingAgentSpec(&.{}, "ask");
            spawn.configuration.parent.state = .value;
            try spawn.configuration.parent.value.set(parent.slice());
            spawn.configuration.model.state = .value;
            try spawn.configuration.model.value.set("model-a");
            const spawned = try storage.configure(&spawn, .{});
            try std.testing.expect(spawned == .accepted);
            const child = spawned.accepted.session;
            try submitTestMessage(&storage, &tmp, "owed-parent-task", "owed-parent-task", parent.slice(), "lead");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            try settleCompactionForTesting(&storage, &tmp, (try storage.admitNextModelAttempt(.{})).?.permit.binding, &.{.compaction});
            const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try submitTestMessage(&storage, &tmp, "owed-child-task", "owed-child-task", child.slice(), "work");
            try std.testing.expect((try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true })).message);
            try storage.settleModelAttemptFailure(successor, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
            if (!case.rerun) try std.testing.expect(storage.testingLane().ready.trusted());
            try std.testing.expect((try storage.admitModelAttempt(.message, .{})) != null);
            try store_testing.drainPeerMail(&storage);
            try std.testing.expect((try storage.admitModelAttempt(.message, .{})) == null);
        }
    }.run);
}

test "a child model handoff is superseded at stop receipt" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try configureTestSession(&storage, "handoff-parent");
            var spawn: wire_request.ConfigureCommand = .{};
            try spawn.key.set("handoff-child");
            spawn.configuration = try shared_fixtures.testingAgentSpec(&.{}, "ask");
            spawn.configuration.parent.state = .value;
            try spawn.configuration.parent.value.set(parent.slice());
            spawn.configuration.model.state = .value;
            try spawn.configuration.model.value.set("model-a");
            const spawned = try storage.configure(&spawn, .{});
            try std.testing.expect(spawned == .accepted);
            const child = spawned.accepted.session;
            try submitTestMessage(&storage, &tmp, "handoff-child-task", "handoff-child-task", child.slice(), "work");
            const admitted = (try storage.admitNextModelAttempt(.{})).?;
            const binding = admitted.permit.binding;
            var stop = try completeSessionStop("handoff-parent-stop", parent.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expect((try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='stop'", .{})) > 0);
            const Launch = struct {
                fn run(calls: *usize) !void {
                    calls.* += 1;
                }
            };
            var calls: usize = 0;
            try storage.withDispatchHandoff(binding, admitted.watch, try storage.durableTicketFor(&binding.session, false), &calls, Launch.run);
            try store_testing.drainPeerMail(&storage);
            try std.testing.expectError(error.SupersededByControl, storage.withDispatchHandoff(binding, admitted.watch, try storage.durableTicketFor(&binding.session, false), &calls, Launch.run));
            try std.testing.expectEqual(@as(usize, 1), calls);
        }
    }.run);
}

test "a model handoff trusts its admission until a control may have reached its Session, and then answers as its read does" {
    const Between = enum { nothing, message, other_admitted, session_stop, parent_stop, interrupt, failed, retried, parent_stop_then_retry, ring_forgot, fenced };
    inline for (comptime std.enums.values(Between)) |between| {
        try store_testing.forEachEngine(struct {
            fn run(case: *store_testing.Case) !void {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const parent = try configureTestSession(&storage, "watch-parent");
                var spawn: wire_request.ConfigureCommand = .{};
                try spawn.key.set("watch-child");
                spawn.configuration = try shared_fixtures.testingAgentSpec(&.{}, "ask");
                spawn.configuration.parent.state = .value;
                try spawn.configuration.parent.value.set(parent.slice());
                spawn.configuration.model.state = .value;
                try spawn.configuration.model.value.set("model-a");
                const spawned = try storage.configure(&spawn, .{});
                try std.testing.expect(spawned == .accepted);
                const child = spawned.accepted.session;
                try submitTestMessage(&storage, &tmp, "watch-task", "watch-task", child.slice(), "work");
                const first = (try storage.admitNextModelAttempt(.{})).?;
                var admitted = first;
                if (between == .parent_stop_then_retry) {
                    try storage.settleModelAttemptFailure(first.permit.binding, .{ .uncorrelated = "watch-temporary" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
                    var stop = try shared_fixtures.completeSessionStop("watch-parent-stop", parent.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE resolution_code IS NULL", .{});
                    admitted = (try shared_fixtures.admitRetryForTesting(&storage)) orelse return error.ExpectedRetry;
                    try std.testing.expectEqualSlices(u8, child.slice(), &admitted.watch.?.session);
                }
                const binding = admitted.permit.binding;
                switch (between) {
                    .nothing, .fenced, .parent_stop_then_retry => {},
                    .message => try submitTestMessage(&storage, &tmp, "watch-later", "watch-later", child.slice(), "more"),
                    .other_admitted => {
                        const other = try configureTestSession(&storage, "watch-other");
                        try submitTestMessage(&storage, &tmp, "watch-other-task", "watch-other-task", other.slice(), "work");
                        try std.testing.expect((try storage.admitNextModelAttempt(.{})) != null);
                    },
                    .session_stop => {
                        var stop = try shared_fixtures.completeSessionStop("watch-stop", child.slice());
                        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    },
                    .parent_stop => {
                        var stop = try shared_fixtures.completeSessionStop("watch-parent-stop", parent.slice());
                        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    },
                    .interrupt => {
                        var interrupt = try shared_fixtures.completeModelInterruption("watch-interrupt", child.slice(), binding);
                        try std.testing.expect(storage.interruptModel(&interrupt, .{}) == .accepted);
                    },
                    .failed => try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "watch-failed" }, .ordinary, .{}),
                    .retried => {
                        try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "watch-temporary" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
                        try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE resolution_code IS NULL", .{});
                        _ = (try shared_fixtures.admitRetryForTesting(&storage)).?;
                    },
                    .ring_forgot => {
                        const changes = storage.lockChanges();
                        changes.forget(changes.newest + 1);
                        storage.unlockChanges();
                    },
                }
                const set = try storage.durableTicket();
                try std.testing.expectEqual(@as(u8, 1), set.len);
                const ticket = set.items[0];
                if (between == .fenced) store_core.fence(&storage, error.CorruptStore) catch {};
                const Launch = struct {
                    fn run(calls: *usize) !void {
                        calls.* += 1;
                    }
                };
                var read_calls: usize = 0;
                const read = storage.withDispatchHandoff(binding, null, ticket, &read_calls, Launch.run);
                var watched_calls: usize = 0;
                const rounds = TwinRounds.start(&storage);
                const watched = storage.withDispatchHandoff(binding, admitted.watch, ticket, &watched_calls, Launch.run);
                if (read) |_| try watched else |err| try std.testing.expectError(err, watched);
                try std.testing.expectEqual(read_calls, watched_calls);
                const trusted = between == .nothing or between == .message or between == .other_admitted or between == .parent_stop;
                if (trusted) try std.testing.expectEqual(@as(u16, 0), rounds.taken()) else if (between != .fenced) try std.testing.expect(rounds.taken() > 0);
                try std.testing.expectEqual(trusted or between == .ring_forgot or between == .parent_stop_then_retry, read_calls == 1);
            }
        }.run);
    }
}

test "two stops fan out one edge at a time across deep and wide idle families" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const root = try configureTestSession(&storage, "stop-tree");
            var nodes: [34]Session = undefined;
            for (&nodes, 0..) |*node, i| {
                var key: [40]u8 = undefined;
                node.* = try configureTestSession(&storage, try std.fmt.bufPrint(&key, "tree-{d}", .{i}));
                const parent = if (i == 0) root else if (i < 16) nodes[i - 1] else nodes[0];
                try store_testing.attach(&storage, parent.slice(), node.slice());
            }
            for ([_][]const u8{ "first-stop", "second-stop" }) |key| {
                var stop = try completeSessionStop(key, root.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            }
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE kind='stop'", .{}));
            try store_testing.drainPeerMail(&storage);
            for (nodes) |node| {
                try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE target_ref=?1 AND kind='stop' AND delivered=1", .{node.slice()}));
                try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE session_ref=?1 AND parent_caused=1", .{node.slice()}));
            }
        }
    }.run);
}

fn agreedReadiness(storage: *Store, sessions: []const change_ring.Id, out: []?ready_set.Readiness) !void {
    var start: usize = 0;
    while (start < sessions.len) : (start += readiness_domain.batch) {
        const end = @min(start + readiness_domain.batch, sessions.len);
        const entry = try store_core.enter(storage.testingLane(), .none);
        defer entry.release();
        var a: reads_domain.ReadAccess = .open(&entry);
        defer a.deinit();
        var probe: readiness_domain.Probe = .{};
        probe.queue(&a, sessions[start..end]);
        try a.run();
        for (out[start..end], 0..) |*answer, at| {
            const found = probe.answers(at, storage.servedSet());
            std.testing.expectEqualDeep(found.statement, found.plain) catch |err| {
                std.debug.print("Session {s}: plain {any}, statement {any}\n", .{ &sessions[start + at], found.plain, found.statement });
                return err;
            };
            try std.testing.expect(found.consistent.plain and found.consistent.statement);
            answer.* = found.plain;
        }
    }
}

fn consistency(storage: *Store, sessions: []const change_ring.Id, out: []@FieldType(readiness_domain.Probe.Answers, "consistent")) !void {
    var start: usize = 0;
    while (start < sessions.len) : (start += readiness_domain.batch) {
        const end = @min(start + readiness_domain.batch, sessions.len);
        const entry = try store_core.enter(storage.testingLane(), .none);
        defer entry.release();
        var a: reads_domain.ReadAccess = .open(&entry);
        defer a.deinit();
        var probe: readiness_domain.Probe = .{};
        probe.queue(&a, sessions[start..end]);
        try a.run();
        for (out[start..end], 0..) |*answer, at| answer.* = probe.answers(at, storage.servedSet()).consistent;
    }
}

test "the plain reads and the consistency rule judge each open Turn as the scoped idle statements do, Session by Session" {
    try store_testing.forEachEngine(struct {
        fn running(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8) !struct { Session, AttemptBinding } {
            const session = try configureTestSessionAsk(storage, key);
            var buffer: [64]u8 = undefined;
            const start = try std.fmt.bufPrint(&buffer, "{s}-start", .{key});
            try submitTestMessage(storage, tmp, start, start, session.slice(), "start");
            return .{ session, (try storage.admitModelAttempt(.message, .{})).?.permit.binding };
        }

        fn answered(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8, name: []const u8) !Session {
            const session, const binding = try running(storage, tmp, key);
            var buffer: [64]u8 = undefined;
            try settleCallsForTesting(storage, tmp, binding, try std.fmt.bufPrint(&buffer, "{s}-calls", .{key}), &.{.{ .item_id = "item", .name = name, .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
            return session;
        }

        fn asking(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8) !Session {
            const session, const binding = try running(storage, tmp, key);
            var buffer: [64]u8 = undefined;
            try settleTwoActionsForTesting(storage, tmp, binding, try std.fmt.bufPrint(&buffer, "{s}-calls", .{key}));
            return session;
        }

        fn idOf(session: Session) change_ring.Id {
            return session.slice()[0..change_ring.id_bytes].*;
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const busy, _ = try running(&storage, &tmp, "busy");
            const waiting = try asking(&storage, &tmp, "waiting");
            const continuing = try answered(&storage, &tmp, "continuing", "unknown");
            const failed, const failed_model = try running(&storage, &tmp, "failed");
            try storage.settleModelAttemptFailure(failed_model, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});

            const unrecorded = try answered(&storage, &tmp, "unrecorded", "unknown");
            try store_testing.exec(&storage, "UPDATE session_state SET turn_continues=0 WHERE session_ref=?1", .{unrecorded.slice()});
            const premature = try asking(&storage, &tmp, "premature");
            try store_testing.exec(&storage, "UPDATE session_state SET turn_continues=1 WHERE session_ref=?1", .{premature.slice()});
            const unbound = try asking(&storage, &tmp, "unbound");
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM action_operation WHERE session_ref=?1 AND call_ordinal=0", .{unbound.slice()});
            const uncalled = try asking(&storage, &tmp, "uncalled");
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM action_operation WHERE session_ref=?1", .{uncalled.slice()});
            try store_testing.withoutForeignKeys(&storage, "UPDATE model_output_item SET " ++ store_testing.unwritten_call_set ++ " WHERE session_ref=?1 AND item_kind=3", .{uncalled.slice()});
            const unproposed = try asking(&storage, &tmp, "unproposed");
            try store_testing.withoutForeignKeys(&storage, "UPDATE model_output_item SET item_kind=1," ++ store_testing.unwritten_call_set ++ " WHERE session_ref=?1 AND item_kind=3", .{unproposed.slice()});

            const private = try answered(&storage, &tmp, "private", "unknown-private");
            try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=(SELECT name_content_id FROM model_output_item WHERE session_ref=?1 AND call_ordinal IS NOT NULL)", .{private.slice()});

            const queued = try configureTestSession(&storage, "queued");
            try submitTestMessage(&storage, &tmp, "queued-message", "queued-message", queued.slice(), "queued");

            const sessions = [_]change_ring.Id{
                idOf(queued),     idOf(busy),      idOf(waiting), idOf(continuing), idOf(failed),     @splat('z'),
                idOf(unrecorded), idOf(premature), idOf(unbound), idOf(uncalled),   idOf(unproposed), idOf(private),
            };
            var found: [sessions.len]@FieldType(readiness_domain.Probe.Answers, "consistent") = undefined;
            try consistency(&storage, &sessions, &found);
            for (sessions[0 .. sessions.len - 1], found[0 .. sessions.len - 1]) |*session, answer| std.testing.expectEqual(answer.statement, answer.plain) catch |err| {
                std.debug.print("Session {s}: plain {}, statements {}\n", .{ session, answer.plain, answer.statement });
                return err;
            };
            for (found[0..6]) |answer| try std.testing.expect(answer.plain);
            for (found[6..11]) |answer| try std.testing.expect(!answer.plain);
            try std.testing.expect(found[11].plain and !found[11].statement);
        }
    }.run);
}

test "the plain reads and the readiness rule answer what the readiness statement derives, Session by Session, in every state the rule reads" {
    try store_testing.forEachEngine(struct {
        const records = testingHostToolRecords(&.{
            .{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a docs page.", .input_schema = "{\"type\":\"object\"}" },
        });
        const digests = blk: {
            @setEvalBranchQuota(1_000_000);
            var out: [records.len][32]u8 = undefined;
            for (&records, &out) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            break :blk out;
        };
        const capacity: action_domain.Capacity = .{ .free_credit = .one, .mcp_open = true };
        const without_bash: action_domain.Capacity = .{ .free_credit = .one, .mcp_open = true, .bash_open = false };
        const rejected = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};

        fn configured(storage: *Store, key: []const u8, tools: []const []const u8) !Session {
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var command = try completeConfiguration(key, "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            command.configuration.tools = try .of(tools);
            command.configuration.permission_mode.state = .value;
            try command.configuration.permission_mode.value.set("bypass");
            const reply = try storage.configure(&command, .{});
            try std.testing.expect(reply == .accepted);
            return reply.accepted.session;
        }

        fn running(storage: *Store, tmp: *std.testing.TmpDir, session: Session, key: []const u8) !AttemptBinding {
            try submitTestMessage(storage, tmp, key, key, session.slice(), "start");
            const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND session_ref=?2", .{ binding.operation_id, session.slice() }));
            return binding;
        }

        fn idOf(session: Session) change_ring.Id {
            return session.slice()[0..change_ring.id_bytes].*;
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const host_tool_set: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
            defer storage.close() catch unreachable;

            const parent = try configured(&storage, "parent", &.{"bash"});
            try settleCallsForTesting(&storage, &tmp, try running(&storage, &tmp, parent, "parent-start"), "parent-calls", &.{
                .{ .item_id = "first", .name = "bash", .encoded_call_id = "first", .decoded_call_id = "first", .encoded_arguments = "{\\\"description\\\":\\\"First\\\",\\\"cmd\\\":\\\"one\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"First\",\"cmd\":\"one\",\"timeout_ms\":null}" },
                .{ .item_id = "held", .name = "bash", .encoded_call_id = "held", .decoded_call_id = "held", .encoded_arguments = "{\\\"description\\\":\\\"Held\\\",\\\"cmd\\\":\\\"two\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Held\",\"cmd\":\"two\",\"timeout_ms\":null}" },
            });
            _ = (try storage.admitActionAttempt((try storage.nextAction(.bash, capacity)).?, 300_000, .{})).?;

            const lanes = try configured(&storage, "lanes", &.{ "bash", "fetch_page", "read_image", "read_transcript", "stop_action" });
            try settleCallsForTesting(&storage, &tmp, try running(&storage, &tmp, lanes, "lanes-start"), "lanes-calls", &.{
                .{ .item_id = "target", .name = "fetch_page", .encoded_call_id = "target", .decoded_call_id = "target", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                .{ .item_id = "stop", .name = "stop_action", .encoded_call_id = "stop", .decoded_call_id = "stop", .encoded_arguments = "{\\\"action\\\":\\\"1\\\"}", .decoded_arguments = "{\"action\":\"1\"}" },
                .{ .item_id = "core", .name = "read_transcript", .encoded_call_id = "core", .decoded_call_id = "core", .encoded_arguments = "{\\\"gone\\\":true}", .decoded_arguments = "{\"gone\":true}" },
                .{ .item_id = "mcp", .name = "fetch_page", .encoded_call_id = "mcp", .decoded_call_id = "mcp", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                .{ .item_id = "local", .name = "read_image", .encoded_call_id = "local", .decoded_call_id = "local", .encoded_arguments = "{\\\"path\\\":\\\"./image.png\\\"}", .decoded_arguments = "{\"path\":\"./image.png\"}" },
                .{ .item_id = "bash", .name = "bash", .encoded_call_id = "bash", .decoded_call_id = "bash", .encoded_arguments = "{\\\"description\\\":\\\"Lane\\\",\\\"cmd\\\":\\\"three\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Lane\",\"cmd\":\"three\",\"timeout_ms\":null}" },
            });
            const target = (try storage.admitActionAttempt((try storage.nextAction(.mcp, without_bash)).?, 300_000, .{})).?.permit.binding;
            const stop = (try storage.nextCoreWork(without_bash)).?.action.binding;
            try std.testing.expect(try storage.stopAction(stop, target.action_id, .{}) == .selected);

            const gone = try configured(&storage, "gone", &.{"bash"});
            const gone_model = try running(&storage, &tmp, gone, "gone-start");
            try settleCallsForTesting(&storage, &tmp, gone_model, "gone-calls", &.{
                .{ .item_id = "gone", .name = "bash", .encoded_call_id = "gone", .decoded_call_id = "gone", .encoded_arguments = "{\\\"description\\\":\\\"Gone\\\",\\\"cmd\\\":\\\"gone\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Gone\",\"cmd\":\"gone\",\"timeout_ms\":null}" },
            });
            const arguments = try store_testing.queryU64(&storage, "SELECT arguments_content_id FROM model_output_item WHERE operation_id=?1 AND call_ordinal IS NOT NULL", .{gone_model.operation_id});
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{arguments});

            const continuing = try configureTestSessionAsk(&storage, "continuing");
            try settleCallsForTesting(&storage, &tmp, try running(&storage, &tmp, continuing, "continuing-start"), "continuing-calls", &rejected);
            const joining = try configureTestSessionAsk(&storage, "joining");
            try settleCallsForTesting(&storage, &tmp, try running(&storage, &tmp, joining, "joining-start"), "joining-calls", &rejected);

            const declining = try configureTestSessionAsk(&storage, "declining");
            try settleTwoActionsForTesting(&storage, &tmp, try running(&storage, &tmp, declining, "declining-start"), "declining-calls");
            const asking = try configureTestSessionAsk(&storage, "asking");
            try settleTwoActionsForTesting(&storage, &tmp, try running(&storage, &tmp, asking, "asking-start"), "asking-calls");

            const retrying = try configureTestSession(&storage, "retrying");
            _ = try running(&storage, &tmp, retrying, "retrying-start");
            const waiting = try configureTestSession(&storage, "waiting");
            try storage.settleModelAttemptFailure(try running(&storage, &tmp, waiting, "waiting-start"), .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = .{
                .waits_ms = retry_policy.default_waits_ms,
                .retry_after_ms = 7_000,
                .retry_after_deadline_ms = 40_000,
            } }, .{});

            const child = try configured(&storage, "child", &.{"bash"});
            try store_testing.attach(&storage, parent.slice(), child.slice());
            try settleCallsForTesting(&storage, &tmp, try running(&storage, &tmp, child, "child-start"), "child-calls", &.{
                .{ .item_id = "owed", .name = "bash", .encoded_call_id = "owed", .decoded_call_id = "owed", .encoded_arguments = "{\\\"description\\\":\\\"Owed\\\",\\\"cmd\\\":\\\"owed\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Owed\",\"cmd\":\"owed\",\"timeout_ms\":null}" },
            });

            const restarted = try configured(&storage, "restarted", &.{"bash"});
            try submitTestMessage(&storage, &tmp, "restarted-dropped", "restarted-dropped", restarted.slice(), "dropped");
            var stop_restarted = try completeSessionStop("restarted-stop", restarted.slice());
            try std.testing.expect(storage.stopSession(&stop_restarted, .{}) == .accepted);
            try settleCallsForTesting(&storage, &tmp, try running(&storage, &tmp, restarted, "restarted-start"), "restarted-calls", &.{
                .{ .item_id = "reached", .name = "bash", .encoded_call_id = "reached", .decoded_call_id = "reached", .encoded_arguments = "{\\\"description\\\":\\\"Reached\\\",\\\"cmd\\\":\\\"reached\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Reached\",\"cmd\":\"reached\",\"timeout_ms\":null}" },
            });
            var stop_restarted_again = try completeSessionStop("restarted-stop-again", restarted.slice());
            try std.testing.expect(storage.stopSession(&stop_restarted_again, .{}) == .accepted);
            const reselected = try configureTestSessionAsk(&storage, "reselected");
            var stop_reselected = try completeSessionStop("reselected-stop", reselected.slice());
            try std.testing.expect(storage.stopSession(&stop_reselected, .{}) == .accepted);
            const reselected_model = try running(&storage, &tmp, reselected, "reselected-start");
            try settleCallsForTesting(&storage, &tmp, reselected_model, "reselected-calls", &rejected);
            try store_testing.exec(&storage, "UPDATE command SET selected_turn_id=?1 WHERE session_ref=?2", .{ reselected_model.turn_id, reselected.slice() });

            const selected = try configured(&storage, "selected", &.{"bash"});
            var stop_selected = try completeSessionStop("selected-stop", selected.slice());
            try std.testing.expect(storage.stopSession(&stop_selected, .{}) == .accepted);
            const selected_model = try running(&storage, &tmp, selected, "selected-start");
            try settleCallsForTesting(&storage, &tmp, selected_model, "selected-calls", &.{
                .{ .item_id = "selected", .name = "bash", .encoded_call_id = "selected", .decoded_call_id = "selected", .encoded_arguments = "{\\\"description\\\":\\\"Selected\\\",\\\"cmd\\\":\\\"selected\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Selected\",\"cmd\":\"selected\",\"timeout_ms\":null}" },
            });
            try store_testing.exec(&storage, "UPDATE command SET selected_turn_id=?1 WHERE session_ref=?2", .{ selected_model.turn_id, selected.slice() });

            const idle_child = try configureTestSession(&storage, "idle-child");
            try store_testing.attach(&storage, parent.slice(), idle_child.slice());

            const importing = try configureTestSession(&storage, "importing");
            const source: history_import_domain.Source = .{ .system = "pi-durable", .version = "pi-durable-1.6.0", .id = "readiness/conversation" };
            const begun = (try storage.beginHistoryImport(importing.slice(), source, 1, .{})).begun;
            const step: history_import_domain.Step = .{ .import_id = begun.import_id, .ordinal = 0 };
            var step_key: [history_import_domain.Step.max_key_bytes]u8 = undefined;
            const item_file = try tmp.dir.createFile(std.testing.io, "imported-item", .{ .read = true });
            try item_file.writeStreamingAll(std.testing.io, "imported");
            try item_file.sync(std.testing.io);
            var item = try store_testing.completeMessage(step.key(&step_key), importing.slice(), item_file, "imported");
            defer item.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect((try storage.appendImportedMessage(&item, null, step, .{})) == .accepted);

            const queued = try configureTestSession(&storage, "queued");
            try submitTestMessage(&storage, &tmp, "queued-message", "queued-message", queued.slice(), "queued");
            try submitTestMessage(&storage, &tmp, "joining-message", "joining-message", joining.slice(), "join");
            try submitTestMessage(&storage, &tmp, "declining-message", "declining-message", declining.slice(), "no");
            try submitTestMessage(&storage, &tmp, "parent-message", "parent-message", parent.slice(), "before the stop");
            try submitTestMessage(&storage, &tmp, "child-message", "child-message", child.slice(), "owed");
            try submitTestMessage(&storage, &tmp, "idle-child-message", "idle-child-message", idle_child.slice(), "owed");
            var stop_parent = try completeSessionStop("parent-stop", parent.slice());
            try std.testing.expect(storage.stopSession(&stop_parent, .{}) == .accepted);
            for ([_]Session{ child, idle_child }) |owed| try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE target_ref=?1 AND kind='stop' AND delivered IS NULL", .{owed.slice()}));
            try store_testing.drainPeerMail(&storage);

            const sessions = [_]change_ring.Id{
                idOf(lanes),     idOf(gone),       idOf(continuing), idOf(joining),   idOf(declining), idOf(asking), idOf(retrying),
                idOf(waiting),   idOf(parent),     idOf(child),      idOf(importing), idOf(queued),    @splat('z'),  idOf(idle_child),
                idOf(restarted), idOf(reselected), idOf(selected),
            };
            var found: [sessions.len]?ready_set.Readiness = undefined;
            try agreedReadiness(&storage, &sessions, &found);

            const lane_work = found[0].?.actions;
            for (std.enums.values(ready_set.Lane)) |lane| try std.testing.expect(lane_work.get(lane) != null);
            try std.testing.expect(lane_work.get(.core).?.key > stop.action_id);
            try std.testing.expect(found[1].?.actions.get(.bash).?.gone);
            try std.testing.expect(found[2].?.continuation != null and found[2].?.message == null);
            try std.testing.expect(found[3].?.open_turn_message != null and found[3].?.message != null and found[3].?.continuation == null);
            try std.testing.expect(found[4].?.declined != null and found[5].?.declined == null);
            try std.testing.expect(found[6].?.retrying and (if (found[6].?.retry_open) |wait| wait.due_at_ms == 0 else true));
            try std.testing.expect(found[7].?.retrying and found[7].?.retry_open.?.due_at_ms > 0);
            try std.testing.expect(found[8].?.message == null and found[8].?.actions.get(.bash) == null);
            try std.testing.expect(found[9].?.message == null and found[9].?.actions.get(.bash) == null);
            try std.testing.expect(found[10].?.message == null);
            try std.testing.expect(found[11].?.message != null);
            try std.testing.expect(found[12] == null);
            try std.testing.expect(found[13].?.message == null);
            try std.testing.expect(found[14].?.actions.get(.bash) == null and found[14].?.message == null);
            try std.testing.expect(found[15].?.continuation == null);
            try std.testing.expect(found[16].?.actions.get(.bash) == null);
        }
    }.run);
}

const Selected = @FieldType(model_admission_domain.Probe.Answers, "plain");

fn agreedSelection(storage: *Store, kind: ModelAdmissionKind, session: *const change_ring.Id) !Selected {
    const entry = try store_core.enter(storage.testingLane(), .none);
    defer entry.release();
    var a: reads_domain.ReadAccess = .open(&entry);
    defer a.deinit();
    var probe: model_admission_domain.Probe = .{};
    try probe.run(&a, kind, session);
    const found = probe.answers(kind, .of(storage.servedSet(), storage.connectionPauses()));
    std.testing.expectEqualDeep(found.statement, found.plain) catch |err| {
        std.debug.print("Session {s}, {s}: plain {any}, statement {any}\n", .{ session, @tagName(kind), found.plain, found.statement });
        return err;
    };
    return found.plain;
}

test "reopening rebuilds waiting weights from current and legacy heads after admission and content deletion" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try check(case, false);
            try check(case, true);
        }

        fn check(case: *store_testing.Case, legacy_head: bool) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const session = before_reopen: {
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const target = try configureTestSession(&storage, "weights-config");
                try submitTestMessage(&storage, &tmp, "weights-first", "weights-first", target.slice(), "removed admission");
                try submitTestMessage(&storage, &tmp, "weights-middle", "weights-middle", target.slice(), "removed content");
                try store_testing.submitTestMessageBound(&storage, &tmp, "weights-last", "weights-last", target.slice(), "survivor", .{ .skills = &.{
                    .{ .name = "skill-a", .bytes = "removed skill" }, .{ .name = "skill-b", .bytes = "kept" },
                } });
                const target_id: change_ring.Id = target.slice()[0..change_ring.id_bytes].*;
                const before = (try agreedSelection(&storage, .message, &target_id)).?;
                try std.testing.expectEqual(@as(u64, "removed admission".len + "removed content".len + "survivor".len), before.message_bytes);
                try std.testing.expectEqual(@as(u64, "removed skill".len + "kept".len), before.skill_bytes);
                const first = try store_testing.queryU64(&storage, "SELECT min(admission_id) FROM admission WHERE session_ref=?1", .{target.slice()});
                const last = try store_testing.queryU64(&storage, "SELECT max(admission_id) FROM admission WHERE session_ref=?1", .{target.slice()});
                const missing = try store_testing.queryU64(&storage, "SELECT content_id FROM admission WHERE session_ref=?1 AND command_key=?2", .{ target.slice(), "weights-middle" });
                const missing_skill = try store_testing.queryU64(&storage, "SELECT content_id FROM context_capture WHERE admission_id=?1 AND position=1", .{last});
                try store_testing.handDelete(&storage, "DELETE FROM content WHERE content_id=?1", .{missing_skill});
                try store_testing.handDelete(&storage, "DELETE FROM admission WHERE admission_id=?1", .{first});
                try store_testing.handDelete(&storage, "DELETE FROM content WHERE content_id=?1", .{missing});
                if (legacy_head) {
                    var buffer: [128]u8 = undefined;
                    const legacy = try std.fmt.bufPrint(&buffer, "{{\"v\":3,\"queue\":{{\"first\":{d},\"last\":{d}}}}}", .{ first, last });
                    try store_testing.writeHeadForTesting(&storage, target.slice(), legacy);
                }
                break :before_reopen target;
            };
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const id: change_ring.Id = session.slice()[0..change_ring.id_bytes].*;
            const chosen = (try agreedSelection(&storage, .message, &id)).?;
            try std.testing.expectEqual(@as(u64, 2), chosen.selected);
            try std.testing.expectEqual(@as(u64, "survivor".len), chosen.message_bytes);
            try std.testing.expectEqual(@as(u64, 2), chosen.skills);
            try std.testing.expectEqual(@as(u64, "kept".len), chosen.skill_bytes);
        }
    }.run);
}

test "picked message skips deleted retry successors and drops a deleted retry" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "range-config");
            const id: change_ring.Id = session.slice()[0..change_ring.id_bytes].*;
            try submitTestMessage(&storage, &tmp, "range-start", "range-start", session.slice(), "start");
            const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});
            var retry: protocol.SessionRetryCommand = .{ .retry_offer = binding.turn_id };
            try retry.session.set(session.slice());
            try retry.key.set("range-retry");
            try std.testing.expect(storage.retrySession(&retry, .{}) == .accepted);
            const alone = (try agreedSelection(&storage, .message, &id)).?;
            try std.testing.expect(alone.session_retry and alone.next_admission == null);
            try submitTestMessage(&storage, &tmp, "range-middle", "range-middle", session.slice(), "middle");
            try submitTestMessage(&storage, &tmp, "range-last", "range-last", session.slice(), "last");
            const before = (try agreedSelection(&storage, .message, &id)).?;
            const last = try store_testing.queryU64(&storage, "SELECT max(admission_id) FROM admission WHERE session_ref=?1", .{session.slice()});
            try std.testing.expect(before.next_admission.?.get() < last);
            try store_testing.handDelete(&storage, "DELETE FROM admission WHERE admission_id=?1", .{before.next_admission.?.get()});
            const after = (try agreedSelection(&storage, .message, &id)).?;
            try std.testing.expectEqual(last, after.next_admission.?.get());
            try std.testing.expectEqual(@as(u64, 1), after.selected);
            try store_testing.handDelete(&storage, "DELETE FROM admission WHERE admission_id=?1", .{last});
            const remaining = (try agreedSelection(&storage, .message, &id)).?;
            try std.testing.expect(remaining.session_retry and remaining.next_admission == null);
            try store_testing.handDelete(&storage, "DELETE FROM admission WHERE admission_id=?1", .{alone.first_admission.get()});
            try std.testing.expect((try agreedSelection(&storage, .message, &id)) == null);
        }
    }.run);
}

test "picked tool continuation waits only for surviving input after the stop cutoff" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "waiting-config");
            const id: change_ring.Id = session.slice()[0..change_ring.id_bytes].*;
            try submitTestMessage(&storage, &tmp, "waiting-old", "waiting-old", session.slice(), "dropped");
            var stop = try completeSessionStop("waiting-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try submitTestMessage(&storage, &tmp, "waiting-start", "waiting-start", session.slice(), "start");
            const turn = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            const calls = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            try settleCallsForTesting(&storage, &tmp, turn, "waiting-calls", &calls);
            try submitTestMessage(&storage, &tmp, "waiting-first", "waiting-first", session.slice(), "first");
            try submitTestMessage(&storage, &tmp, "waiting-second", "waiting-second", session.slice(), "second");
            for ([_][]const u8{ "waiting-first", "waiting-second" }) |key| {
                try std.testing.expect((try agreedSelection(&storage, .tool_continuation, &id)) == null);
                try store_testing.handDelete(&storage, "DELETE FROM admission WHERE session_ref=?1 AND command_key=?2", .{ session.slice(), key });
            }
            var previous: u64 = 1;
            var first: u64 = 0;
            for ([_]u64{ 1, 32, 512 }) |count| {
                if (count > previous) try shared_fixtures.addEarlierStops(&storage, session.slice(), previous, count, 0);
                previous = count;
                var work: store_testing.ReadWork = .{};
                try work.begin(case, &storage);
                defer work.cancel();
                const continued = (try agreedSelection(&storage, .tool_continuation, &id)).?;
                const units = try work.finish();
                if (count == 1) first = units;
                errdefer std.debug.print("{d} stops used {d} reads, first used {d}\n", .{ count, units, first });
                try std.testing.expect(units > 0 and units <= first + 32);
                try std.testing.expectEqual(turn.turn_id, continued.turn_id.?.get());
                try std.testing.expectEqual(@as(u64, 0), continued.selected);
            }
        }
    }.run);
}

test "the plain reads and the admission rule select what the scoped selection statements derive, Session by Session, in every admission state" {
    try store_testing.forEachEngine(struct {
        const rejected = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};

        fn running(storage: *Store, tmp: *std.testing.TmpDir, session: Session, key: []const u8) !AttemptBinding {
            try submitTestMessage(storage, tmp, key, key, session.slice(), "start");
            const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND session_ref=?2", .{ binding.operation_id, session.slice() }));
            return binding;
        }

        const Failed = struct { session: Session, turn: u64 };

        fn failed(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8, start: []const u8) !Failed {
            const session = try configureTestSession(storage, key);
            const binding = try running(storage, tmp, session, start);
            try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});
            return .{ .session = session, .turn = binding.turn_id };
        }

        fn retry(storage: *Store, turn: Failed, key: []const u8) !void {
            var command: protocol.SessionRetryCommand = .{ .retry_offer = turn.turn };
            try command.session.set(turn.session.slice());
            try command.key.set(key);
            try std.testing.expect(storage.retrySession(&command, .{}) == .accepted);
        }

        fn stop(storage: *Store, session: Session, key: []const u8) !void {
            var command = try completeSessionStop(key, session.slice());
            try std.testing.expect(storage.stopSession(&command, .{}) == .accepted);
        }

        fn idOf(session: Session) change_ring.Id {
            return session.slice()[0..change_ring.id_bytes].*;
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const joining = try configureTestSessionAsk(&storage, "joining");
            const joining_turn = try running(&storage, &tmp, joining, "joining-start");
            try settleCallsForTesting(&storage, &tmp, joining_turn, "joining-calls", &rejected);
            const continuing = try configureTestSessionAsk(&storage, "continuing");
            try submitTestMessage(&storage, &tmp, "continuing-first", "continuing-first", continuing.slice(), "first");
            try settleCallsForTesting(&storage, &tmp, try running(&storage, &tmp, continuing, "continuing-start"), "continuing-calls", &rejected);
            const asking = try configureTestSessionAsk(&storage, "asking");
            try settleTwoActionsForTesting(&storage, &tmp, try running(&storage, &tmp, asking, "asking-start"), "asking-calls");
            const busy = try configureTestSession(&storage, "busy");
            _ = try running(&storage, &tmp, busy, "busy-start");
            const reselected = try configureTestSessionAsk(&storage, "reselected");
            try stop(&storage, reselected, "reselected-stop");
            const reselected_model = try running(&storage, &tmp, reselected, "reselected-start");
            try settleCallsForTesting(&storage, &tmp, reselected_model, "reselected-calls", &rejected);
            try store_testing.exec(&storage, "UPDATE command SET selected_turn_id=?1 WHERE session_ref=?2", .{ reselected_model.turn_id, reselected.slice() });

            const compacting_turn = try failed(&storage, &tmp, "compacting", "compacting-start");
            const compacting = compacting_turn.session;
            try retry(&storage, compacting_turn, "compacting-retry");
            var patch: wire_request.ConfigureCommand = .{};
            try patch.key.set("compacting-threshold");
            try patch.session.set(compacting.slice());
            patch.configuration.compaction_trigger.state = .value;
            try patch.configuration.compaction_trigger.value.set("1");
            patch.configuration.output_reservation.state = .value;
            try patch.configuration.output_reservation.value.set("1");
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
            const later: [50000]u8 = @splat('x');
            try submitTestMessage(&storage, &tmp, "compacting-later", "compacting-later", compacting.slice(), &later);
            const compaction = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(compaction));
            try settleCompactionForTesting(&storage, &tmp, compaction, &.{.compaction});

            const retry_first = try failed(&storage, &tmp, "retry-first", "retry-first-start");
            const retry_later = try failed(&storage, &tmp, "retry-later", "retry-later-start");

            const fresh = try configureTestSession(&storage, "fresh");
            try submitTestMessage(&storage, &tmp, "fresh-message", "fresh-message", fresh.slice(), "hello");
            const skilled = try configureTestSession(&storage, "skilled");
            try store_testing.submitTestMessageBound(&storage, &tmp, "skilled-first", "skilled-first", skilled.slice(), "use them", .{ .skills = &.{
                .{ .name = "skill-a", .bytes = "skill a" }, .{ .name = "skill-b", .bytes = "skill b" },
            } });
            try store_testing.submitTestMessageBound(&storage, &tmp, "skilled-second", "skilled-second", skilled.slice(), "and this", .{ .skills = &.{
                .{ .name = "skill-c", .bytes = "skill c" },
            } });
            try submitTestMessage(&storage, &tmp, "joining-message", "joining-message", joining.slice(), "join");
            try submitTestMessage(&storage, &tmp, "asking-message", "asking-message", asking.slice(), "no");
            try submitTestMessage(&storage, &tmp, "busy-message", "busy-message", busy.slice(), "wait");
            const stopped = try configureTestSession(&storage, "stopped");
            try submitTestMessage(&storage, &tmp, "stopped-dropped", "stopped-dropped", stopped.slice(), "dropped");
            try stop(&storage, stopped, "stopped-stop");
            try submitTestMessage(&storage, &tmp, "stopped-kept", "stopped-kept", stopped.slice(), "kept");
            try retry(&storage, retry_first, "retry-first-retry");
            try submitTestMessage(&storage, &tmp, "retry-first-message", "retry-first-message", retry_first.session.slice(), "after the retry");
            try retry(&storage, retry_later, "retry-later-retry");
            try submitTestMessage(&storage, &tmp, "retry-later-message", "retry-later-message", retry_later.session.slice(), "before the retry");
            const retried = try store_testing.queryU64(&storage, "SELECT min(admission_id) FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{retry_later.session.slice()});
            const behind = try store_testing.queryU64(&storage, "SELECT max(admission_id) FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{retry_later.session.slice()});
            const swapping: u64 = 1_000_000_000;
            try store_testing.exec(&storage, "UPDATE admission SET admission_id=?1 WHERE admission_id=?2", .{ swapping, retried });
            try store_testing.exec(&storage, "UPDATE admission SET admission_id=?1 WHERE admission_id=?2", .{ retried, behind });
            try store_testing.exec(&storage, "UPDATE admission SET admission_id=?1 WHERE admission_id=?2", .{ behind, swapping });

            const parent = try configureTestSession(&storage, "parent");
            const child = try configureTestSession(&storage, "child");
            try store_testing.attach(&storage, parent.slice(), child.slice());
            try submitTestMessage(&storage, &tmp, "child-message", "child-message", child.slice(), "owed");
            try stop(&storage, parent, "parent-stop");
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE target_ref=?1 AND kind='stop' AND delivered IS NULL", .{child.slice()}));
            try store_testing.drainPeerMail(&storage);

            const importing = try configureTestSession(&storage, "importing");
            const source: history_import_domain.Source = .{ .system = "pi-durable", .version = "pi-durable-1.6.0", .id = "admission/conversation" };
            const begun = (try storage.beginHistoryImport(importing.slice(), source, 1, .{})).begun;
            const step: history_import_domain.Step = .{ .import_id = begun.import_id, .ordinal = 0 };
            var step_key: [history_import_domain.Step.max_key_bytes]u8 = undefined;
            const item_file = try tmp.dir.createFile(std.testing.io, "imported-item", .{ .read = true });
            try item_file.writeStreamingAll(std.testing.io, "imported");
            try item_file.sync(std.testing.io);
            var item = try store_testing.completeMessage(step.key(&step_key), importing.slice(), item_file, "imported");
            defer item.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect((try storage.appendImportedMessage(&item, null, step, .{})) == .accepted);

            const sessions = [_]change_ring.Id{
                idOf(fresh),      idOf(skilled),             idOf(joining),             idOf(continuing), idOf(asking), idOf(busy),  idOf(reselected),
                idOf(compacting), idOf(retry_first.session), idOf(retry_later.session), idOf(stopped),    idOf(parent), idOf(child), idOf(importing),
                @splat('z'),
            };
            const kinds = std.enums.values(ModelAdmissionKind);
            var found: [sessions.len][kinds.len]Selected = undefined;
            for (&sessions, &found) |*session, *each| for (kinds, each) |kind, *answer| {
                answer.* = try agreedSelection(&storage, kind, session);
            };

            const message = @backingInt(ModelAdmissionKind.message);
            const open_turn = @backingInt(ModelAdmissionKind.open_turn_message);
            const continuation = @backingInt(ModelAdmissionKind.tool_continuation);
            try std.testing.expect(found[0][message].?.selected == 1 and found[0][message].?.turn_id == null and found[0][open_turn] == null);
            try std.testing.expect(found[1][message].?.selected == 2 and found[1][message].?.skills == 3);
            try std.testing.expectEqual(joining_turn.turn_id, found[2][open_turn].?.turn_id.?.get());
            try std.testing.expect(found[2][message] != null and found[2][continuation] == null);
            try std.testing.expect(found[3][continuation].?.selected == 0 and found[3][message] == null);
            try std.testing.expect(found[3][continuation].?.first_admission.get() < found[3][continuation].?.cutoff.get());
            for (found[4..7]) |each| for (each) |answer| try std.testing.expect(answer == null);
            try std.testing.expect(found[7][continuation] != null and found[7][message] == null);
            try std.testing.expect(found[8][message].?.selected == 1 and found[8][message].?.session_retry);
            const left_waiting = try store_testing.queryU64(&storage, "SELECT max(admission_id) FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{retry_first.session.slice()});
            try std.testing.expectEqual(left_waiting, found[8][message].?.next_admission.?.get());
            try std.testing.expect(found[9][message].?.selected == 2 and found[9][message].?.session_retry and found[9][message].?.next_admission == null);
            try std.testing.expect(found[10][message].?.selected == 1);
            try std.testing.expect(found[10][message].?.first_admission.get() > try store_testing.queryU64(&storage, "SELECT max(admission_cutoff) FROM command WHERE session_ref=?1", .{stopped.slice()}));
            for (found[11..]) |each| for (each) |answer| try std.testing.expect(answer == null);

            storage.changePauses(.{ .pause = .{ .name = "codex", .until_ms = std.math.maxInt(i64) } });
            for (&sessions) |*session| for (kinds) |kind| try std.testing.expect(try agreedSelection(&storage, kind, session) == null);
            storage.changePauses(.{ .lift = "codex" });
        }
    }.run);
}

test "the dispatch work read leaves out a Session whose blocked Operations are malformed" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Malformed = enum { unrecorded, premature };
            for (std.enums.values(Malformed)) |malformed| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSessionAsk(&storage, "malformed-config");
                try submitTestMessage(&storage, &tmp, "malformed", "malformed", session.slice(), "start");
                const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                switch (malformed) {
                    .unrecorded => {
                        const calls = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
                        try settleCallsForTesting(&storage, &tmp, first, "malformed-metadata", &calls);
                        try store_testing.exec(&storage, "UPDATE session_state SET turn_continues=0", .{});
                    },
                    .premature => {
                        try settleTwoActionsForTesting(&storage, &tmp, first, "malformed-config");
                        try store_testing.exec(&storage, "UPDATE session_state SET turn_continues=1 WHERE open_turn_id<>0", .{});
                    },
                }
                try std.testing.expect(!storage.isFenced());
                try expectNoModelWork(&storage);
                try std.testing.expect(try storage.admitNextModelAttempt(.{}) == null);
            }
        }
    }.run);
}

test "the dispatch work read leaves out a Session whose blocked Operation's calls fail the tool outcome rule" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "outcome-admission");
            try submitTestMessage(&storage, &tmp, "outcome", "outcome", session.slice(), "start");
            const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, first, "outcome-admission");
            try store_testing.withoutForeignKeys(&storage, "UPDATE model_output_item SET " ++ store_testing.unwritten_call_set ++ " WHERE item_kind=3", .{});
            try std.testing.expect(!storage.isFenced());
            try expectNoModelWork(&storage);
        }
    }.run);
}

test "an admission's commit reads the request's settings where its message carries reads, as their own round does" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "config");
            {
                try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "one");
                var view: TestingPage = undefined;
                var settings: HistoricalSettings = undefined;
                const admitted = (try storage.admitModelAttemptInto(.message, .{}, .{ .view = view.pageFor(&storage), .settings = &settings })).?;
                const binding = admitted.permit.binding;
                if (!case.rerun) try std.testing.expectEqual(case.engine == .mysql, admitted.request_started);
                if (!admitted.request_started) view.open(&storage, binding);
                defer view.close();
                const before = storage.testing_content_work.rounds;
                try view.settings(&settings);
                try std.testing.expectEqual(before + @intFromBool(!admitted.request_started), storage.testing_content_work.rounds);
                var plain_view: TestingPage = undefined;
                var plain: HistoricalSettings = undefined;
                plain_view.open(&storage, binding);
                defer plain_view.close();
                try std.testing.expect(try plain_view.validateOutputsStep());
                const fallback = try plain_view.page.coverage();
                try std.testing.expectEqualDeep(fallback, try view.page.coverage());
                try std.testing.expectEqualDeep(plain_view.page.current_declares, view.page.current_declares);
                try std.testing.expectEqual(plain_view.page.compound_inputs, view.page.compound_inputs);
                try plain_view.settings(&plain);
                inline for (.{ "operation", "compaction_trigger", "output_reservation", "reasoning_effort", "starting_effort", "codec", "provider", "session_affinity", "tool_count" }) |field|
                    try std.testing.expectEqual(@field(plain, field), @field(settings, field));
                inline for (.{ "model", "workspace", "store", "session" }) |field|
                    try std.testing.expectEqualStrings(@field(plain, field).slice(), @field(settings, field).slice());
                try std.testing.expectEqual(plain.baseline_instructions.content_id, settings.baseline_instructions.content_id);
                try std.testing.expectEqual(plain.baseline_instructions.length, settings.baseline_instructions.length);
                try std.testing.expectEqual(plain_view.page.output_boundary, view.page.output_boundary);
                try std.testing.expectEqual(plain_view.page.output_frontier, view.page.output_frontier);
                try std.testing.expectEqual(plain_view.page.tool_set_id, view.page.tool_set_id);
            }
        }
    }.run);
}

test "an admission joining an open MySQL group still carries the request's settings read, so the start costs no round of its own" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun or case.engine != .mysql) return;
            for ([_]bool{ false, true }) |attached| try admit(case, attached);
        }

        fn admit(case: *store_testing.Case, attached: bool) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "grouped");
            if (attached) {
                const parent = try configureTestSession(&storage, "grouped-parent");
                try store_testing.attach(&storage, parent.slice(), session.slice());
            }
            try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "one");
            var view: TestingPage = undefined;
            var settings: HistoricalSettings = undefined;
            const deferral = storage.queue().groupForTesting();
            defer deferral.end();
            const admitted = (try storage.admitModelAttemptInto(.message, .{}, .{ .view = view.pageFor(&storage), .settings = &settings })).?;
            try std.testing.expect(admitted.request_started);
            defer view.close();
            const before = storage.testing_content_work.rounds;
            try view.settings(&settings);
            try std.testing.expectEqual(before, storage.testing_content_work.rounds);
            try storage.closeGroup();
        }
    }.run);
}

test "a member admitted earlier and opened just before an admission reads its settings with that admission, and keeps a cold read when the admission writes nothing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const opened = try configureTestSession(&storage, "opened");
            const next = try configureTestSession(&storage, "next");
            try submitTestMessage(&storage, &tmp, "one", "one", opened.slice(), "one");
            const first = (try storage.admitModelAttemptInto(.message, .{}, null)).?;
            const mapped = try @import("../../os/pages.zig").Mapped(model_admission_domain.AdmissionPreparation).map();
            defer mapped.unmap();
            mapped.value.init();
            defer mapped.value.deinit();
            var out: [2]model_admission_domain.AttemptAdmission = undefined;
            for ([_]bool{ false, true }) |writes| {
                var view: TestingPage = undefined;
                var settings: HistoricalSettings = undefined;
                view.pageFor(&storage).open(first.permit.binding);
                defer view.close();
                if (writes) try submitTestMessage(&storage, &tmp, "two", "two", next.slice(), "two");
                const start: historical_domain.RequestStart = .{ .view = view.pageFor(&storage), .settings = &settings, .opened = true };
                try std.testing.expectEqual(@intFromBool(writes), try storage.admitModels(.message, .{}, start, mapped.value, &out));
                const before = storage.testing_content_work.rounds;
                try view.settings(&settings);
                try std.testing.expectEqualStrings(opened.slice(), settings.session.slice());
                const carried = writes and store_testing.engineOf(storage.testingLane()).batches();
                try std.testing.expectEqual(carried, before == storage.testing_content_work.rounds);
            }
        }
    }.run);
}

fn admitHomedChats(storage: *Store, tmp: *std.testing.TmpDir, prefix: []const u8, cold: bool, chats: *[2]change_ring.Id) ![2]model_admission_domain.AttemptAdmission {
    for (0..2) |home| {
        var name_buffer: [48]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "{s}-{d}", .{ prefix, home });
        const session = try store_testing.configureTestSessionHomedOn(storage, @intCast(home), @intCast(storage.lanes().len), name);
        chats[home] = session.slice()[0..change_ring.id_bytes].*;
        try submitTestMessage(storage, tmp, name, name, session.slice(), "m");
    }
    const mapped = try @import("../../os/pages.zig").Mapped(model_admission_domain.AdmissionPreparation).map();
    defer mapped.unmap();
    mapped.value.init();
    defer mapped.value.deinit();
    var out: [2]model_admission_domain.AttemptAdmission = undefined;
    var admitted: usize = 0;
    for (storage.lanes()) |_| {
        if (admitted == out.len) break;
        if (cold) {
            for (storage.lanes()) |*lane| lane.ready.distrust();
        }
        admitted += try storage.admitModels(.message, .{}, null, mapped.value, out[admitted..]);
    }
    try std.testing.expectEqual(@as(usize, out.len), admitted);
    return out;
}

fn modelRoutes(case: *store_testing.Case) !void {
    if (case.rerun) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    if (storage.lanes().len > 1) {
        for ([_]bool{ true, false }) |cold| {
            var prefix_buffer: [32]u8 = undefined;
            const prefix = try std.fmt.bufPrint(&prefix_buffer, "l1-model-{d}", .{@intFromBool(cold)});
            var chats: [2]change_ring.Id = undefined;
            const pair = try admitHomedChats(&storage, &tmp, prefix, cold, &chats);
            try std.testing.expect(!std.mem.eql(u8, &pair[0].session, &pair[1].session));
            try std.testing.expect(pair[0].permit.binding.operation_id != pair[1].permit.binding.operation_id);
            for (pair) |admission| try std.testing.expect(std.mem.eql(u8, &admission.session, &chats[0]) or std.mem.eql(u8, &admission.session, &chats[1]));
            try std.testing.expect(!storage.isFenced());
        }
        return;
    }
    const session = try store_testing.configureTestSessionHomedOn(&storage, 1, 2, "route");
    try submitTestMessage(&storage, &tmp, "one", "one", session.slice(), "one");
    const mapped = try @import("../../os/pages.zig").Mapped(model_admission_domain.AdmissionPreparation).map();
    defer mapped.unmap();
    mapped.value.init();
    defer mapped.value.deinit();
    var out: [1]model_admission_domain.AttemptAdmission = undefined;
    const lane = storage.testingLane();
    lane.ready.distrust();
    lane.count = 2;
    defer lane.count = 1;
    const next = switch (try storage.admitModelPassForTesting(.message, mapped.value, &out, .{ .select = .{} })) {
        .next => |work| work,
        .done => return error.TestUnexpectedResult,
    };
    try std.testing.expect(next == .select);
    try std.testing.expectEqualStrings(session.slice(), &next.select.target.?);
    try std.testing.expect(!storage.isFenced());
    lane.count = 1;
    try std.testing.expectEqual(1, try storage.admitModels(.message, .{}, null, mapped.value, &out));
}

test "a cold model survey hands a Session homed on another lane back as a target instead of writing it" {
    try store_testing.forEachEngine(modelRoutes);
}

test "L1 T01 model routes admit each chat's call on its home lane, cold and warm" {
    try store_testing.forEachEngine(modelRoutes);
}

test "a request start reads the first history round from where its caller remembers the Session resuming, with the admission or after it, and a stale memory costs only that round" {
    try store_testing.forEachEngine(struct {
        const Variant = enum { right, no_memory, other_position, other_base, other_tools };

        const Memory = struct {
            session: []const u8,
            resume_from: ?historical_domain.Resume,

            fn of(context: *anyopaque, session: []const u8) ?historical_domain.Resume {
                const memory: *const Memory = @ptrCast(@alignCast(context));
                return if (std.mem.eql(u8, memory.session, session)) memory.resume_from else null;
            }
        };

        fn walk(view: *TestingPage, after: u64, buffer: []u8) ![]const u8 {
            while (!try view.validateOutputsStep()) {}
            _ = try view.coverage();
            view.expectTools(.all);
            var out = std.Io.Writer.fixed(buffer);
            var rendered: [16 * 1024]u8 = undefined;
            var position: TestingHistoryCursor = .{ .position = after };
            while (try position.next(view)) |entry| try out.print("{d}:{s};", .{ entry.position, try renderTestingEntry(view, entry, &rendered) });
            var tool: historical_domain.HistoricalTool = .{};
            while (try view.nextTool(&tool)) try out.print("tool {s};", .{tool.name.slice()});
            return out.buffered();
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "ahead-config");
            try submitTestMessage(&storage, &tmp, "ahead-0", "ahead-0", session.slice(), "question");
            var binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const items = [_][]const u8{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"};
            var names: [std.enums.values(Variant).len][32]u8 = undefined;
            for (std.enums.values(Variant), &names) |variant, *name| {
                var last: TestingPage = undefined;
                var last_settings: HistoricalSettings = undefined;
                last.open(&storage, binding);
                try last.settings(&last_settings);
                var scratch: [8 * 1024]u8 = undefined;
                _ = try walk(&last, 0, &scratch);
                var end: u64 = 0;
                while (try last.nextEntry(end)) |entry| end = entry.position;
                const right: historical_domain.Resume = .{
                    .after_position = end,
                    .keys = last.resumeKeys(),
                    .tool_set = last.page.tool_set_id,
                    .tools = .all,
                };
                last.close();
                try std.testing.expect(end != 0);

                try settleItemsForTesting(&storage, &tmp, binding, &items, "answer");
                const key = try std.fmt.bufPrint(name, "ahead-{t}", .{variant});
                try submitTestMessage(&storage, &tmp, key, key, session.slice(), "follow-up");
                var remembered = right;
                switch (variant) {
                    .right, .no_memory, .other_position => {},
                    .other_base => remembered.keys.base += 1,
                    .other_tools => remembered.tool_set += 1,
                }
                var memory: Memory = .{ .session = session.slice(), .resume_from = if (variant == .no_memory) null else remembered };
                var view: TestingPage = undefined;
                var settings: HistoricalSettings = undefined;
                const start: historical_domain.RequestStart = .{
                    .view = view.pageFor(&storage),
                    .settings = &settings,
                    .remembered = .{ .context = &memory, .of = Memory.of },
                };
                const admitted = (try storage.admitModelAttemptInto(.message, .{}, start)).?;
                binding = admitted.permit.binding;
                if (!case.rerun) try std.testing.expectEqual(case.engine == .mysql, admitted.request_started);
                try std.testing.expectEqualStrings(session.slice(), &admitted.session);
                if (!admitted.request_started) {
                    view.open(&storage, binding);
                    start.resumeFor(&admitted.session);
                }
                defer view.close();
                const after = if (variant == .other_position) 0 else right.after_position;
                const rounds = ViewRounds.start(&storage);
                try view.settings(&settings);
                var buffer: [8 * 1024]u8 = undefined;
                const read = try walk(&view, after, &buffer);
                const ahead: u16 = (if (admitted.request_started) @as(u16, 0) else 1) + @intFromBool(variant != .right);
                try std.testing.expectEqual(ahead, rounds.taken().rounds);

                var plain_view: TestingPage = undefined;
                var plain_settings: HistoricalSettings = undefined;
                plain_view.open(&storage, binding);
                defer plain_view.close();
                try plain_view.settings(&plain_settings);
                var plain_buffer: [8 * 1024]u8 = undefined;
                try std.testing.expectEqualStrings(try walk(&plain_view, after, &plain_buffer), read);
                try std.testing.expect(std.mem.indexOf(u8, read, "follow-up") != null);
                try std.testing.expect(std.mem.indexOf(u8, read, "tool ") != null);
            }
        }
    }.run);
}

test "a request reads a history item larger than its page in one content round, whatever window its caller reads in" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "large-config");
            var large: [40 * 1024]u8 = undefined;
            for (&large, 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast(index % 26));
            try submitTestMessage(&storage, &tmp, "large", "large", session.slice(), &large);
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var view: TestingPage = undefined;
            var settings: HistoricalSettings = undefined;
            view.open(&storage, binding);
            defer view.close();
            try view.settings(&settings);
            while (!try view.validateOutputsStep()) {}
            var position: TestingHistoryCursor = .{ .position = 0 };
            var rendered: [48 * 1024]u8 = undefined;
            var found = false;
            while (try position.next(&view)) |entry| {
                if (entry.kind == .operation) continue;
                const rounds = ViewRounds.start(&storage);
                const text = try renderTestingEntry(&view, entry, &rendered);
                if (text.len != large.len) continue;
                try std.testing.expectEqualStrings(&large, text);
                try std.testing.expectEqual(1, rounds.taken().content_rounds);
                found = true;
            }
            try std.testing.expect(found);
        }
    }.run);
}

test "an admission decides the tool offer from the Session's stored offer key, and the test build checks it against the stale rule" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "offer-config");
            const items = [_][]const u8{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"};
            try submitTestMessage(&storage, &tmp, "offer-0", "offer-0", session.slice(), "first");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expect(try store_testing.queryU64(&storage, "SELECT offer_key FROM session_state WHERE session_ref=?1", .{session.slice()}) != 0);
            try std.testing.expectEqual(
                try store_testing.queryU64(&storage, "SELECT tool_set_id FROM model_call WHERE operation_id=?1", .{first.operation_id}),
                try store_testing.queryU64(&storage, "SELECT offer_set FROM session_state WHERE session_ref=?1", .{session.slice()}),
            );
            try settleItemsForTesting(&storage, &tmp, first, &items, "answer");

            try store_testing.exec(&storage, "UPDATE session_state SET offer_set=offer_set+1000 WHERE session_ref=?1", .{session.slice()});
            try submitTestMessage(&storage, &tmp, "offer-1", "offer-1", session.slice(), "second");
            try std.testing.expect(try storage.admitNextModelAttempt(.{}) == null);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "model admission skips Sessions of a provider the Host does not serve" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const settings = try completeConfiguration("unserved", "", workspace, "model-a");
            var message: wire_request.MessageCommand = .{ .configuration = settings.configuration };
            try message.key.set("unserved");
            message.text = try testingBytesContent(&tmp, "unserved-message", "wait for a Host that serves me");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            {
                var storage: Store = undefined;
                try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = protocol.servedBuiltIns(.endpoint) });
                defer storage.close() catch unreachable;
                try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
            }
            {
                var storage: Store = undefined;
                try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = protocol.Served{} });
                defer storage.close() catch unreachable;
                try std.testing.expect(try storage.admitNextModelAttempt(.{}) == null);
            }
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = protocol.servedBuiltIns(.endpoint) });
            defer storage.close() catch unreachable;
            try std.testing.expect(try storage.admitNextModelAttempt(.{}) != null);
        }
    }.run);
}

test "tool continuation selection never visits a Turn waiting for its tool results, in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var rounds: [2]u16 = undefined;
            for (&rounds, 0..) |*cost, pass| {
                var name_buffer: [32]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buffer, "waiting-{d}", .{pass});
                var config_buffer: [40]u8 = undefined;
                const config = try std.fmt.bufPrint(&config_buffer, "{s}-config", .{name});
                const session = try configureTestSessionAsk(&storage, config);
                try submitTestMessage(&storage, &tmp, name, name, session.slice(), "propose");
                const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                try settleTwoActionsForTesting(&storage, &tmp, binding, config);
                const counter = TwinRounds.start(&storage);
                try std.testing.expect((try storage.admitModelAttempt(.tool_continuation, .{})) == null);
                cost.* = counter.taken();
            }
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE outcome_code IS NULL", .{}));
            try std.testing.expectEqual(rounds[0], rounds[1]);
        }
    }.run);
}

test "model admission work excludes failed historical Operation population, in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |overflow| {
                const small = try Measure.run(case, 8, overflow);
                const large = try Measure.run(case, 1024, overflow);
                try std.testing.expectEqual(small, large);
            }
        }

        const Measure = struct {
            fn run(engine: *store_testing.Case, population: usize, overflow: bool) !u16 {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "config");
                try submitTestMessage(&storage, &tmp, "input", "input", session.slice(), "retain");
                const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try store_testing.exec(&storage, "UPDATE model_call SET admission_position=100000 WHERE resolution_code IS NULL; UPDATE session_state SET next_position=100001", .{});
                try store_testing.exec(&storage, failed_purpose_operations_sql, .{ population, current.operation_id });
                try storage.settleModelAttemptFailure(current, .{ .uncorrelated = if (overflow) "overflow" else "provider_http_422" }, if (overflow) .context_overflow else .ordinary, .{});
                try submitTestMessage(&storage, &tmp, "pending", "pending", session.slice(), "pending input");

                const counter = TwinRounds.start(&storage);
                const admitted = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const taken = counter.taken();
                try std.testing.expectEqual(if (overflow) ModelOperationKind.compaction else ModelOperationKind.assistant_response, try storage.modelOperationKind(admitted));
                try std.testing.expectEqual(@as(u64, if (overflow) 1 else 0), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
                return taken;
            }
        };
    }.run);
}

test "model admission work excludes accepted compaction base history, in rounds" {
    const Cases = struct {
        const history_rounds = 128;

        const Seed = struct {
            tmp: std.testing.TmpDir = undefined,
            storage: Store = undefined,
            history: ?Measure.History = null,

            fn build(self: *Seed, case: *store_testing.Case, rounds: usize) !void {
                self.tmp = std.testing.tmpDir(.{});
                errdefer self.tmp.cleanup();
                try store_testing.testingStore(case, &self.storage, &self.tmp, std.testing.io);
                errdefer self.storage.close() catch unreachable;
                self.history = try Measure.writeHistory(&self.storage, &self.tmp, rounds);
            }

            fn deinit(self: *Seed) void {
                if (self.history == null) return;
                self.storage.close() catch unreachable;
                self.tmp.cleanup();
            }
        };

        fn run(shared_mysql_seed: *Seed, case: *store_testing.Case) !void {
            var sqlite_seed: Seed = .{};
            defer sqlite_seed.deinit();
            const seed = if (case.engine == .mysql) shared_mysql_seed else &sqlite_seed;
            if (seed.history == null) {
                try std.testing.expect(!case.rerun);
                try seed.build(case, history_rounds);
            }
            var reference: Seed = .{};
            defer reference.deinit();
            try reference.build(case, 8);
            for ([_]Measure.Suffix{ .unchanged, .low, .high, .missing }) |suffix| {
                const small = try measureBranch(&reference, case, 8, suffix);
                const large = try measureBranch(seed, case, history_rounds, suffix);
                try std.testing.expectEqual(small, large);
            }
        }

        fn measureBranch(seed: *Seed, case: *store_testing.Case, rounds: u64, suffix: Measure.Suffix) !u16 {
            if (case.engine == .sqlite and suffix == .missing)
                return Measure.measure(&seed.storage, &seed.tmp, seed.history.?, suffix);
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var branch: Store = undefined;
            try store_testing.StoreFork.openCurrent(case, &seed.storage, &seed.tmp, &branch, &tmp);
            defer branch.close() catch unreachable;
            try std.testing.expectEqual(3 * rounds, try store_testing.queryU64(&branch, "SELECT count(*) FROM model_call", .{}));
            return Measure.measure(&branch, &tmp, seed.history.?, suffix);
        }

        const Measure = struct {
            const Suffix = enum { unchanged, low, high, missing };

            const History = struct { session: Session, current: AttemptBinding };

            fn writeHistory(storage: *Store, tmp: *std.testing.TmpDir, population: usize) !History {
                const session = try configureTestSession(storage, "config");
                try submitTestMessage(storage, tmp, "input", "input", session.slice(), "retain");
                var current = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                for (0..population) |index| {
                    try storage.settleModelAttemptFailure(current, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                    const base = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
                    try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(base));
                    try settleCompactionForTesting(storage, tmp, base, &.{.compaction});
                    current = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
                    if (index + 1 != population) {
                        const call = TestingCall{ .item_id = "old-item", .name = "unknown", .encoded_call_id = "old-call", .decoded_call_id = "old-call", .encoded_arguments = "{}", .decoded_arguments = "{}" };
                        try settleCallsForTestingWithFaults(storage, tmp, current, "old-output", &.{call}, .{}, null);
                        current = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
                    }
                }
                return .{ .session = session, .current = current };
            }

            fn measure(storage: *Store, tmp: *std.testing.TmpDir, history: History, suffix: Suffix) !u16 {
                const session = history.session;
                const current = history.current;
                if (suffix == .unchanged) {
                    try storage.settleModelAttemptFailure(current, .{ .uncorrelated = "network" }, .ordinary, .{});
                } else {
                    const call = TestingCall{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" };
                    try settleCallsForTestingWithFaults(storage, tmp, current, "output", &.{call}, .{}, switch (suffix) {
                        .low => "{\"input_tokens\":1,\"output_tokens\":0}",
                        .high => "{\"input_tokens\":1000,\"output_tokens\":0}",
                        .missing => null,
                        .unchanged => unreachable,
                    });
                }
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("policy");
                try patch.session.set(session.slice());
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set("1000");
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                try submitTestMessage(storage, tmp, "pending", "pending", session.slice(), "");
                const counter = TwinRounds.start(storage);
                const admitted = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const taken = counter.taken();
                try std.testing.expectEqual(if (suffix == .high) ModelOperationKind.compaction else ModelOperationKind.assistant_response, try storage.modelOperationKind(admitted));
                try std.testing.expectEqual(@as(u64, if (suffix == .high) 1 else 0), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
                return taken;
            }
        };
    };
    var shared_mysql_seed: Cases.Seed = .{};
    defer shared_mysql_seed.deinit();
    try store_testing.forEachEngineWith(.{&shared_mysql_seed}, Cases.run);
}

test "model admission work excludes usage-covered accepted tool and instruction history, in rounds" {
    const Cases = struct {
        const history_count = 128;
        const populations = [_]Measure.Population{ .rejection, .action, .instruction };

        const Seed = struct {
            tmp: std.testing.TmpDir = undefined,
            storage: Store = undefined,
            session: ?Session = null,

            fn build(self: *Seed, case: *store_testing.Case, count: usize, kind: Measure.Population) !void {
                self.tmp = std.testing.tmpDir(.{});
                errdefer self.tmp.cleanup();
                try store_testing.testingStore(case, &self.storage, &self.tmp, std.testing.io);
                errdefer self.storage.close() catch unreachable;
                self.session = try Measure.writeHistory(&self.storage, &self.tmp, count, kind);
            }

            fn deinit(self: *Seed) void {
                if (self.session == null) return;
                self.storage.close() catch unreachable;
                self.tmp.cleanup();
            }
        };

        fn run(mysql_seeds: *[populations.len]Seed, case: *store_testing.Case) !void {
            for (populations, mysql_seeds) |kind, *mysql_seed| {
                var sqlite_seed: Seed = .{};
                defer sqlite_seed.deinit();
                const seed = if (case.engine == .mysql) mysql_seed else &sqlite_seed;
                if (seed.session == null) {
                    try std.testing.expect(!case.rerun);
                    try seed.build(case, history_count, kind);
                }
                var reference: Seed = .{};
                defer reference.deinit();
                try reference.build(case, 8, kind);
                for ([_]bool{ false, true }) |compact| {
                    const small = try measureBranch(&reference, case, 8, kind, compact);
                    const large = try measureBranch(seed, case, history_count, kind, compact);
                    if (small != large) std.debug.print("usage-history round bound failed engine={s} replay={} kind={s} compact={} small={d} large={d}\n", .{ @tagName(case.engine), case.rerun, @tagName(kind), compact, small, large });
                    try std.testing.expectEqual(small, large);
                }
            }
        }

        fn measureBranch(seed: *Seed, case: *store_testing.Case, count: usize, kind: Measure.Population, compact: bool) !u16 {
            if (case.engine == .sqlite and compact)
                return Measure.measure(&seed.storage, &seed.tmp, seed.session.?, count, kind, compact);
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var branch: Store = undefined;
            try store_testing.StoreFork.openCurrent(case, &seed.storage, &seed.tmp, &branch, &tmp);
            defer branch.close() catch unreachable;
            const operations: u64 = if (kind == .action) 2 * count else count;
            try std.testing.expectEqual(operations, try store_testing.queryU64(&branch, "SELECT count(*) FROM model_call", .{}));
            return Measure.measure(&branch, &tmp, seed.session.?, count, kind, compact);
        }

        const Measure = struct {
            const Population = enum { rejection, action, instruction };

            fn writeHistory(storage: *Store, tmp: *std.testing.TmpDir, population: usize, kind: Population) !Session {
                const session = try configureTestSession(storage, "config");
                if (kind == .action) {
                    var tools: wire_request.ConfigureCommand = .{};
                    try tools.key.set("tools");
                    try tools.session.set(session.slice());
                    tools.configuration.tools.state = .value;
                    try tools.configuration.tools.append("bash");
                    tools.configuration.permission_mode.state = .value;
                    try tools.configuration.permission_mode.value.set("bypass");
                    try std.testing.expect(try storage.configure(&tools, .{}) == .accepted);
                }
                for (0..population) |index| try writeEntry(storage, tmp, session, kind, index, null);
                return session;
            }

            fn writeEntry(storage: *Store, tmp: *std.testing.TmpDir, session: Session, kind: Population, index: usize, usage_text: ?[]const u8) !void {
                const call = TestingCall{ .item_id = "item", .name = if (kind == .action) "bash" else "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = if (kind == .action) "{\\\"description\\\":\\\"Run no-op\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}" else "{}", .decoded_arguments = if (kind == .action) "{\"description\":\"Run no-op\",\"cmd\":\"true\",\"timeout_ms\":null}" else "{}" };
                const instructions: [400]u8 = @splat('x');
                var key: [64]u8 = undefined;
                if (kind == .instruction) {
                    var patch: wire_request.ConfigureCommand = .{};
                    try patch.key.set(try std.fmt.bufPrint(&key, "instructions-{d}", .{index}));
                    try patch.session.set(session.slice());
                    patch.configuration.instructions = try testingBytesContent(tmp, "instruction", &instructions);
                    defer patch.removeTemporaryContent(std.testing.io) catch unreachable;
                    try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                }
                const message_key = try std.fmt.bufPrint(&key, "message-{d}", .{index});
                try submitTestMessage(storage, tmp, "input", message_key, session.slice(), "old input");
                const binding = (try storage.admitModelAttempt(.message, .{}) orelse return error.MissingPressureInput).permit.binding;
                if (kind == .instruction and usage_text == null) {
                    try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_http_422" }, .ordinary, .{});
                } else {
                    try settleCallsForTestingWithFaults(storage, tmp, binding, "output", &.{call}, .{}, usage_text);
                }
                if (kind == .action) {
                    const action = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 1000, .{}) orelse return error.MissingPressureAction).permit.binding;
                    _ = try storage.settleActionAttempt(action, .succeeded, "result", .{});
                    if (usage_text == null) {
                        const continuation = (try storage.admitModelAttempt(.tool_continuation, .{}) orelse return error.MissingPressureContinuation).permit.binding;
                        try storage.settleModelAttemptFailure(continuation, .{ .uncorrelated = "provider_http_422" }, .ordinary, .{});
                    }
                }
            }

            fn measure(storage: *Store, tmp: *std.testing.TmpDir, session: Session, population: usize, kind: Population, compact: bool) !u16 {
                const instructions: [400]u8 = @splat('x');
                const usage_text = if (compact)
                    if (kind == .instruction) "{\"input_tokens\":99900,\"output_tokens\":0}" else "{\"input_tokens\":99999,\"output_tokens\":0}"
                else
                    "{\"input_tokens\":1,\"output_tokens\":0}";
                try writeEntry(storage, tmp, session, kind, population, usage_text);
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("policy");
                try patch.session.set(session.slice());
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set("100000");
                if (kind == .instruction) {
                    patch.configuration.instructions = try testingBytesContent(tmp, "pending-instruction", &instructions);
                }
                defer patch.removeTemporaryContent(std.testing.io) catch unreachable;
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                if (kind == .instruction) {
                    var clear: wire_request.ConfigureCommand = .{};
                    try clear.key.set("clear");
                    try clear.session.set(session.slice());
                    clear.configuration.instructions = try testingBytesContent(tmp, "clear-instruction", "");
                    defer clear.removeTemporaryContent(std.testing.io) catch unreachable;
                    try std.testing.expect(try storage.configure(&clear, .{}) == .accepted);
                }
                try submitTestMessage(storage, tmp, "pending", "pending", session.slice(), "");
                const counter = TwinRounds.start(storage);
                const admitted = (try storage.admitNextModelAttempt(.{}) orelse return error.MissingPressureAdmission).permit.binding;
                const taken = counter.taken();
                try std.testing.expectEqual(if (compact) ModelOperationKind.compaction else ModelOperationKind.assistant_response, try storage.modelOperationKind(admitted));
                try std.testing.expectEqual(@as(u64, if (compact) 1 else 0), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
                if (kind == .instruction) try std.testing.expectEqual(@as(u64, @intCast(population + 1 + @as(usize, if (compact) 0 else 2))), try store_testing.queryU64(storage, "SELECT count(*) FROM conversation_entry WHERE source_revision IS NOT NULL", .{}));
                return taken;
            }
        };
    };
    var mysql_seeds: [Cases.populations.len]Cases.Seed = @splat(.{});
    defer for (&mysql_seeds) |*seed| seed.deinit();
    try store_testing.forEachEngineWith(.{&mysql_seeds}, Cases.run);
}

test "an MCP call waiting for its lane does not hide later core work, and no call starts without a free slot" {
    try store_testing.forEachEngine(struct {
        fn propose(storage: *Store, tmp: anytype, key: []const u8, name: []const u8) !u64 {
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var configure = try completeConfiguration(key, "", try canonicalCwd(std.testing.io, &workspace), "model-a");
            configure.configuration.tools = try .of(&.{ "fetch_page", "find_tools" });
            configure.configuration.permission_mode.state = .value;
            try configure.configuration.permission_mode.value.set("bypass");
            const session = (try storage.configure(&configure, .{})).accepted.session;
            var input_buffer: [64]u8 = undefined;
            const input_key = try std.fmt.bufPrint(&input_buffer, "input-{s}", .{key});
            try submitTestMessage(storage, tmp, input_key, input_key, session.slice(), "work");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var output_buffer: [64]u8 = undefined;
            const output_key = try std.fmt.bufPrint(&output_buffer, "output-{s}", .{key});
            try settleCallsForTesting(storage, tmp, model, output_key, &.{.{ .item_id = "item", .name = name, .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
            return store_testing.queryU64(storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{model.operation_id});
        }
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var digests: [shared_fixtures.membership_records.len][32]u8 = undefined;
            const host_tools = shared_fixtures.membershipToolSet(&digests);
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tools });
            defer storage.close() catch unreachable;
            const mcp_action = try propose(&storage, &tmp, "older-mcp", "fetch_page");
            const core_action = try propose(&storage, &tmp, "later-core", "find_tools");
            try std.testing.expect(mcp_action < core_action);
            for ([_]usize{ 0, 1, 2 }) |free| {
                const capacity = @import("../../execution_turn.zig").DispatchCapacity.fromFree(free, true);
                const work = try storage.dispatchWork(false, capacity);
                try std.testing.expect(!work.core and !work.bash);
                try std.testing.expectEqual(capacity.hasCredit(), work.mcp);
                const selected = try storage.nextCoreWork(capacity) orelse {
                    try std.testing.expect(!capacity.hasCredit());
                    continue;
                };
                try std.testing.expectEqual(mcp_action, selected.mcp.action_id);
            }
            try std.testing.expectEqual(core_action, (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = false })).?.action.binding.action_id);
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE attempt_ordinal=0 AND authorized=1 AND resolution_code IS NULL", .{}));
            const core = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = false })).?.action;
            try std.testing.expect(try storage.succeedCoreCall(core.binding, "Found", .{}));
            const blocked = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = false });
            try std.testing.expect(!blocked.core and !blocked.mcp);
            const resumed = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
            try std.testing.expect(!resumed.core and resumed.mcp);
        }
    }.run);
}

test "a Session retry resumes its saved peer task and tool result before later input, including after compaction" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |compact| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "receiver");
                var path: [protocol.max_workspace_bytes]u8 = undefined;
                var config = try completeConfiguration("sender", "", try canonicalCwd(std.testing.io, &path), "model-a");
                config.configuration.tools = try .of(&.{"message_agent"});
                const sender = (try storage.configure(&config, .{})).accepted.session;
                try submitTestMessage(&storage, &tmp, "delegate", "delegate", sender.slice(), "Delegate this task");
                const delegation = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                var args_buf: [128]u8 = undefined;
                const args = try std.fmt.bufPrint(&args_buf, "{{\"id\":\"{s}\",\"text\":\"Inspect the report\"}}", .{session.slice()});
                var encoded_buf: [160]u8 = undefined;
                const encoded = try std.fmt.bufPrint(&encoded_buf, "{{\\\"id\\\":\\\"{s}\\\",\\\"text\\\":\\\"Inspect the report\\\"}}", .{session.slice()});
                try settleCallsForTesting(&storage, &tmp, delegation, "send-task", &.{.{ .item_id = "send", .name = "message_agent", .encoded_call_id = "delegate", .decoded_call_id = "delegate", .encoded_arguments = encoded, .decoded_arguments = args }});
                const send = (try storage.nextCoreWork(.fromFree(1, true))).?.action.binding;
                try std.testing.expect(try store_testing.sendMessage(&storage, send, session.slice(), null));
                const finish_sender = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
                try store_testing.settleAnswerTestTurn(&storage, &tmp, finish_sender, "sent", &.{.{ .encoded = "sent", .decoded = "sent" }});

                const task = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                try settleCallsForTesting(&storage, &tmp, task, "inspect", &.{.{ .item_id = "read", .name = "bash", .encoded_call_id = "inspect", .decoded_call_id = "inspect", .encoded_arguments = "{\\\"description\\\":\\\"Read the report\\\",\\\"cmd\\\":\\\"cat report\\\"}", .decoded_arguments = "{\"description\":\"Read the report\",\"cmd\":\"cat report\"}" }});
                const action = (try storage.admitNextActionAttempt(.fromFree(1, true), 300_000, .{})).?.permit.binding;
                try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try storage.settleActionAttempt(action, .succeeded, "Saved report contents", .{})).outcome);
                const failed = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
                try storage.settleModelAttemptFailure(failed, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});
                const view = try store_core.activityPageForTesting(&storage, .{ .session = session });
                var retry: protocol.SessionRetryCommand = .{ .retry_offer = view.work.work.actions.retry_offer orelse return error.MissingRetryOffer };
                try retry.session.set(session.slice());
                try retry.key.set("retry");
                try std.testing.expect(storage.retrySession(&retry, .{}) == .accepted);
                const pending = try store_core.activityPageForTesting(&storage, .{ .session = session });
                try std.testing.expectEqual(view.count, pending.count);
                try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(session.slice())).pending_messages);

                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("change-threshold");
                try patch.session.set(session.slice());
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set(if (compact) "1" else "10000");
                patch.configuration.output_reservation.state = .value;
                try patch.configuration.output_reservation.value.set("1");
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                const later: [50000]u8 = @splat('x');
                try submitTestMessage(&storage, &tmp, "later", "later", session.slice(), &later);
                const report = try shared_fixtures.testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
                defer std.testing.allocator.free(report);
                var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, report, .{});
                defer parsed.deinit();
                const estimate = try std.fmt.parseInt(u64, parsed.value.object.get("session").?.object.get("context_estimate").?.string, 10);
                try std.testing.expectEqual(compact, estimate >= (if (compact) @as(u64, 1) else 10000));
                try std.testing.expectError(error.InjectedAttemptCommitFailure, storage.admitModelAttempt(.message, .{ .attempt_before_commit = true }));
                try storage.close();
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                try std.testing.expect(first.turn_id != failed.turn_id);
                try std.testing.expectEqual(first.turn_id, try store_testing.queryU64(&storage, "SELECT turn_id FROM admission WHERE command_key='retry'", .{}));
                const response = if (compact) response: {
                    try std.testing.expectEqual(ModelOperationKind.compaction, try storage.modelOperationKind(first));
                    try settleCompactionForTesting(&storage, &tmp, first, &.{.compaction});
                    try std.testing.expect((try storage.admitModelAttempt(.message, .{})) == null);
                    break :response (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
                } else first;
                try std.testing.expectEqual(first.turn_id, response.turn_id);
                var history: TestingPage = undefined;
                history.open(&storage, response);
                defer history.close();
                var settings: HistoricalSettings = undefined;
                try history.settings(&settings);
                try std.testing.expectEqual(ModelOperationKind.assistant_response, settings.operation);
                try std.testing.expectEqual(@as(?u64, if (compact) 1 else 10000), settings.compaction_trigger);
                var cursor: TestingHistoryCursor = .{};
                const original = (try cursor.next(&history)).?;
                try std.testing.expectEqual(historical_domain.HistoricalEntryKind.user, original.kind);
                try std.testing.expectEqualStrings(sender.slice(), original.sender.?.slice());
                var bytes: [128]u8 = undefined;
                try std.testing.expectEqualStrings("Inspect the report", try renderTestingEntry(&history, original, &bytes));
                try std.testing.expectEqual(historical_domain.HistoricalEntryKind.provider_output, (try cursor.next(&history)).?.kind);
                try std.testing.expectEqual(historical_domain.HistoricalEntryKind.tool_results, (try cursor.next(&history)).?.kind);
                var out = std.Io.Writer.fixed(&bytes);
                try shared_fixtures.readTestingContent(&history, (try history.nextToolResult()).?.output.?, &out);
                try std.testing.expectEqualStrings("Saved report contents", out.buffered());
                try std.testing.expect((try history.nextToolResult()) == null);
                if (compact) try std.testing.expectEqual(historical_domain.HistoricalEntryKind.provider_output, (try cursor.next(&history)).?.kind);
                try std.testing.expect((try cursor.next(&history)) == null);
                try std.testing.expectEqual(@as(u64, 1), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
                try store_testing.settleAnswerTestTurn(&storage, &tmp, response, "retry-answer", &.{.{ .encoded = "done", .decoded = "done" }});
                var joined = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                if (try storage.modelOperationKind(joined) == .compaction) {
                    try settleCompactionForTesting(&storage, &tmp, joined, &.{.compaction});
                    joined = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                }
                try std.testing.expectEqual(response.turn_id, joined.turn_id);
                const applied = try store_testing.observeCommandForTesting(&storage, "later");
                try std.testing.expect(applied.requestState().? == .processing);
            }
        }
    }.run);
}

test "a Session retry sends the model configured after the failure and each earlier Message once" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "receiver");
            try submitTestMessage(&storage, &tmp, "person", "person", session.slice(), "Earlier person message");
            const answered = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try store_testing.settleAnswerTestTurn(&storage, &tmp, answered, "answered", &.{.{ .encoded = "answered", .decoded = "answered" }});
            var path: [protocol.max_workspace_bytes]u8 = undefined;
            var config = try completeConfiguration("sender", "", try canonicalCwd(std.testing.io, &path), "model-a");
            config.configuration.tools = try .of(&.{"message_agent"});
            const sender = (try storage.configure(&config, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "delegate", "delegate", sender.slice(), "Delegate this task");
            const delegation = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            var args_buf: [128]u8 = undefined;
            const args = try std.fmt.bufPrint(&args_buf, "{{\"id\":\"{s}\",\"text\":\"Inspect the report\"}}", .{session.slice()});
            var encoded_buf: [160]u8 = undefined;
            const encoded = try std.fmt.bufPrint(&encoded_buf, "{{\\\"id\\\":\\\"{s}\\\",\\\"text\\\":\\\"Inspect the report\\\"}}", .{session.slice()});
            try settleCallsForTesting(&storage, &tmp, delegation, "send-task", &.{.{ .item_id = "send", .name = "message_agent", .encoded_call_id = "delegate", .decoded_call_id = "delegate", .encoded_arguments = encoded, .decoded_arguments = args }});
            const send = (try storage.nextCoreWork(.fromFree(1, true))).?.action.binding;
            try std.testing.expect(try store_testing.sendMessage(&storage, send, session.slice(), null));
            const finish_sender = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
            try store_testing.settleAnswerTestTurn(&storage, &tmp, finish_sender, "sent", &.{.{ .encoded = "sent", .decoded = "sent" }});
            const failed = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try storage.settleModelAttemptFailure(failed, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});

            var switch_model: wire_request.ConfigureCommand = .{};
            try switch_model.key.set("switch-model");
            try switch_model.session.set(session.slice());
            switch_model.configuration.model.state = .value;
            try switch_model.configuration.model.value.set("model-b");
            try std.testing.expect(try storage.configure(&switch_model, .{}) == .accepted);
            var retry: protocol.SessionRetryCommand = .{ .retry_offer = failed.turn_id };
            try retry.session.set(session.slice());
            try retry.key.set("retry");
            try std.testing.expect(storage.retrySession(&retry, .{}) == .accepted);

            const retried = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try std.testing.expect(retried.turn_id != failed.turn_id);
            var history: TestingPage = undefined;
            history.open(&storage, retried);
            defer history.close();
            var settings: HistoricalSettings = undefined;
            try history.settings(&settings);
            try std.testing.expectEqualStrings("model-b", settings.model.slice());
            var cursor: TestingHistoryCursor = .{};
            var bytes: [128]u8 = undefined;
            const person = (try cursor.next(&history)).?;
            try std.testing.expectEqual(historical_domain.HistoricalEntryKind.user, person.kind);
            try std.testing.expect(person.sender == null);
            try std.testing.expectEqualStrings("Earlier person message", try renderTestingEntry(&history, person, &bytes));
            try std.testing.expectEqual(historical_domain.HistoricalEntryKind.provider_output, (try cursor.next(&history)).?.kind);
            const peer = (try cursor.next(&history)).?;
            try std.testing.expectEqual(historical_domain.HistoricalEntryKind.user, peer.kind);
            try std.testing.expectEqualStrings(sender.slice(), peer.sender.?.slice());
            try std.testing.expectEqualStrings("Inspect the report", try renderTestingEntry(&history, peer, &bytes));
            try std.testing.expect((try cursor.next(&history)) == null);
        }
    }.run);
}

test "model admission rebuilds pending instructions and captures on reopen and projects each once" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const session = before_reopen: {
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const target = try configureTestSession(&storage, "pending-config");
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("pending-patch");
                try patch.session.set(target.slice());
                patch.configuration.instructions = try testingBytesContent(&tmp, "pending-update", "new instructions");
                defer patch.removeTemporaryContent(std.testing.io) catch unreachable;
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                try store_testing.writeHeadForTesting(&storage, target.slice(), @import("../../session_state.zig").detail.idle_text);
                break :before_reopen target;
            };
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const capture: @import("../domain/agents_md.zig").Candidate = .{ .directory = "/repo", .text = "project instructions" };
            try store_testing.submitTestMessageBound(&storage, &tmp, "pending-first", "pending-first", session.slice(), "first", .{
                .agents_md = &.{capture},
                .skills = &.{ .{ .name = "demo", .bytes = "demo body" }, .{ .name = "other", .bytes = "other body" } },
            });
            try store_testing.submitTestMessageBound(&storage, &tmp, "pending-second", "pending-second", session.slice(), "second", .{ .agents_md = &.{capture} });
            const position = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{session.slice()});
            const ordinal = try store_testing.queryU64(&storage, "SELECT coalesce(max(entry_ordinal),0)+1 FROM conversation_entry WHERE session_ref=?1", .{session.slice()});
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const entries = [_][]const u8{ capture.text, "first", "demo body", "other body", "second", "new instructions" };
            for (entries, 0..) |bytes, index| {
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e JOIN content c ON c.content_id=e.content_id " ++
                    "WHERE e.session_ref=?1 AND e.session_position=?2 AND e.entry_ordinal=?3 AND c.digest=?4", .{ session.slice(), position + index, ordinal + index, store_testing.Blob{ .bytes = &@import("../../content_string.zig").digest(bytes) } }));
            }
            try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "provider_http_422" }, .ordinary, .{});
            try submitTestMessage(&storage, &tmp, "pending-third", "pending-third", session.slice(), "third");
            try std.testing.expect((try storage.admitNextModelAttempt(.{})) != null);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND source_revision=2", .{session.slice()}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND source_capture_sequence IS NOT NULL", .{session.slice()}));
        }
    }.run);
}

test "settling a Bash result commits independently before normal continuation admission" {
    try store_testing.forEachEngine(struct {
        const Case = enum { sole, first_of_two, second_of_two, stopped, settlement_fails, admission_fails };
        const Answer = struct { outcome: ?ActionSettlement.Outcome, admitted: ?AttemptBinding, failure: ?anyerror };

        fn run(store_case: *store_testing.Case) !void {
            for (std.enums.values(Case)) |case| {
                const result = try answer(store_case, case);
                errdefer std.debug.print("case {s}\n", .{@tagName(case)});
                try std.testing.expectEqual(case == .sole or case == .second_of_two, result.admitted != null);
                switch (case) {
                    .settlement_fails => {
                        try std.testing.expectEqual(error.InjectedCommitFailure, result.failure.?);
                        try std.testing.expectEqual(null, result.outcome);
                    },
                    .admission_fails => {
                        try std.testing.expectEqual(.effect, result.outcome.?);
                        try std.testing.expectEqual(error.InjectedAttemptCommitFailure, result.failure.?);
                    },
                    else => try std.testing.expectEqual(null, result.failure),
                }
            }
        }

        fn answer(store_case: *store_testing.Case, case: Case) !Answer {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(store_case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "chain-settle", "bypass");
            try submitTestMessage(&storage, &tmp, "chain-settle-input", "chain-settle-message", session.slice(), "run");
            const model = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            const capacity = action_domain.Capacity.fromFree(2, false);
            var input: action_domain.ActionExecutionInput = undefined;
            const pair = case == .first_of_two or case == .second_of_two;
            const first = (try shared_fixtures.settleLaunchCall(&storage, &tmp, model, capacity, .{}, &input, pair) orelse
                (try storage.admitNextBash(capacity, 1234, .{}, &input)).?).permit.binding;
            const faults: Faults = switch (case) {
                .settlement_fails => .{ .before_commit = true },
                .admission_fails => .{ .attempt_before_commit = true },
                else => .{},
            };
            if (case == .second_of_two) {
                const second = (try storage.admitNextBash(capacity, 1234, .{}, &input)).?.permit.binding;
                _ = try storage.settleActionAttempt(first, .succeeded, "first done", .{});
                return settle(&storage, second, faults);
            }
            if (case == .stopped) {
                var stop = try completeSessionStop("chain-settle-stop", session.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            }
            return settle(&storage, first, faults);
        }

        fn settle(storage: *Store, binding: ActionAttemptBinding, faults: Faults) !Answer {
            var answered: Answer = .{ .outcome = null, .admitted = null, .failure = null };
            if (storage.settleActionAttempt(binding, .succeeded, "done", faults)) |settlement| {
                answered.outcome = settlement.outcome;
                if (storage.admitModelAttempt(.tool_continuation, faults)) |admission| {
                    answered.admitted = if (admission) |value| value.permit.binding else null;
                } else |err| answered.failure = err;
            } else |err| answered.failure = err;
            return answered;
        }
    }.run);
}

const DeferredAdmission = struct {
    const transition = @import("../transition.zig");
    const T = model_admission_domain.AdmitModel;
    const Answer = transition.Plan(T).Answer;
    const Reason = enum { offer, floor, pressure };

    fn failedCompaction(storage: *Store, tmp: *std.testing.TmpDir, session: Session) !AttemptBinding {
        try submitTestMessage(storage, tmp, "anchor", "anchor", session.slice(), "first");
        inline for (.{ .{ "big", 600 }, .{ "middle", 120 }, .{ "small", 30 }, .{ "last", 10 } }) |item| {
            const bytes: [item[1]]u8 = @splat('x');
            try submitTestMessage(storage, tmp, item[0], item[0], session.slice(), &bytes);
        }
        return failCompaction(storage);
    }

    fn failCompaction(storage: *Store) !AttemptBinding {
        const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "context_overflow" }, .context_overflow, .{});
        try storage.saveModelFacts(&.{.{ .id = "model-a", .context_window = 100, .output_limit = null, .efforts = .initOne(.low), .provider = "openai" }}, null, null);
        const full = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try storage.settleModelAttemptFailure(full, .{ .uncorrelated = "context_overflow" }, .context_overflow, .{});
        return first;
    }

    fn settleUsage(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding) !void {
        try store_testing.settleItemsForTestingWithUsage(storage, tmp, binding, &.{
            "{\"type\":\"message\",\"id\":\"covered-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}",
        }, "done", "{\"input_tokens\":990,\"output_tokens\":0}");
    }

    fn pending(storage: *Store, tmp: *std.testing.TmpDir, reason: Reason) !Session {
        const session = if (reason == .floor) try configureTestSession(storage, "deferred") else try configureTestSessionAsk(storage, "deferred");
        switch (reason) {
            .offer => {
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("change-offer");
                patch.session = session;
                patch.configuration.tools = try .of(&.{ "bash", "web_search" });
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                try ModelOracle.submit(storage, tmp, session, "offer", 0);
            },
            .floor => _ = try failedCompaction(storage, tmp, session),
            .pressure => {
                try ModelOracle.submit(storage, tmp, session, "before-pressure", 0);
                const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("pressure-policy");
                patch.session = session;
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set("1000");
                patch.configuration.output_reservation.state = .value;
                try patch.configuration.output_reservation.value.set("0");
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                const text: [39]u8 = @splat('x');
                try store_testing.submitTestMessageParts(storage, tmp, "parts", session.slice(), &.{
                    .{ .bytes = &text },
                    .{ .bytes = @embedFile("../../codecs/fixtures/image-input/pixel.png"), .kind = .{ .image = .{} } },
                });
                try settleUsage(storage, tmp, binding);
            },
        }
        return session;
    }

    fn held(lane: *store_core.Lane, inputs: []const T.Input, answers: []Answer) !transition.Selection {
        return transition.applyGroup(lane, T, inputs, answers, .{});
    }

    fn apply(storage: *Store, kind: ModelAdmissionKind, sessions: []const Session, answers: []Answer, grouped: bool, replay: bool) !void {
        var contexts: [3]T.Context = undefined;
        var inputs: [3]T.Input = undefined;
        for (sessions, 0..) |session, i| inputs[i] = T.input(storage.testingLane(), kind, session.slice()[0..change_ring.id_bytes].*, i + 1, null, &contexts[i]);
        var start: usize = 0;
        while (start < sessions.len) {
            const end = if (grouped) sessions.len else start + 1;
            const selected = try storage.queue().write(held, storage.testingLane(), .{ inputs[start..end], answers[start..end] });
            try std.testing.expect(selected.len > 0);
            if (!replay) try std.testing.expectEqual(if (answers[start].verdict == .deferred) @as(usize, 1) else end - start, selected.len);
            for (selected.slice(), 0..) |index, i| try std.testing.expectEqual(i, index);
            start += selected.len;
        }
    }

    fn readyPeers(storage: *Store, tmp: *std.testing.TmpDir, kind: ModelAdmissionKind, peers: []const Session, first: []const AttemptBinding) !void {
        for (peers, first, 0..) |session, binding, i| {
            if (kind == .tool_continuation) {
                try settleCallsForTesting(storage, tmp, binding, "peer-output", &.{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
            } else {
                try shared_fixtures.settleMessagesForTesting(storage, tmp, binding, 1, false, null);
                try ModelOracle.submit(storage, tmp, session, "waiting", i);
            }
        }
    }

    fn widePending(reason: Reason, case: *store_testing.Case) !void {
        if (case.rerun) return;
        for ([_]bool{ false, true }) |cold| try pendingPeers(reason, cold, case);
    }

    fn pendingPeers(reason: Reason, cold: bool, case: *store_testing.Case) !void {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var peers: [15]Session = undefined;
        var first: [peers.len]AttemptBinding = undefined;
        const kind: ModelAdmissionKind = if (reason == .floor) .tool_continuation else .message;
        const owner = switch (reason) {
            .floor => owner: {
                const session = try configureTestSession(&storage, "floor-owner");
                try ModelOracle.submit(&storage, &tmp, session, "anchor", 0);
                const large: [600]u8 = @splat('x');
                try submitTestMessage(&storage, &tmp, "large", "large", session.slice(), &large);
                const parts: [65]store_testing.MessagePart = @splat(.{ .bytes = "x" });
                try store_testing.submitTestMessageParts(&storage, &tmp, "newest", session.slice(), &parts);
                for (&peers, 0..) |*peer, i| {
                    var key: [32]u8 = undefined;
                    peer.* = try configureTestSessionAsk(&storage, try std.fmt.bufPrint(&key, "peer-{d}", .{i}));
                }
                _ = try failCompaction(&storage);
                for (peers, &first, 0..) |peer, *binding, i| {
                    try ModelOracle.submit(&storage, &tmp, peer, "first", i);
                    binding.* = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                }
                break :owner session;
            },
            .pressure => owner: {
                try ModelOracle.seed(&storage, &tmp, &peers, &first);
                break :owner try pending(&storage, &tmp, .pressure);
            },
            .offer => unreachable,
        };
        try readyPeers(&storage, &tmp, kind, &peers, &first);
        var out: [peers.len + 1]ModelOracle.Admission = undefined;
        _ = try storage.dispatchWork(false, .fromFree(out.len, true));
        var picks: [1]ready_set.Pick = undefined;
        const oldest = storage.testingLane().ready.oldestModels(.of(storage.servedSet(), storage.connectionPauses()), kind, &picks);
        try std.testing.expectEqual(1, oldest.len);
        try std.testing.expectEqualStrings(owner.slice(), &oldest[0].session);
        const mapped = try @import("../../os/pages.zig").Mapped(ModelOracle.Preparation).map();
        defer mapped.unmap();
        const preparation = mapped.value;
        preparation.init();
        defer preparation.deinit();
        if (cold) storage.testingLane().ready.distrust();
        try std.testing.expectEqual(peers.len, try storage.admitModels(kind, .{}, null, preparation, &out));
        for (peers, out[0..peers.len]) |session, admission| {
            try std.testing.expectEqualStrings(session.slice(), &admission.watch.?.session);
            try ModelOracle.checkBinding(&storage, admission);
        }
        try std.testing.expect(preparation.pending() and !preparation.pendingReady());
        try shared_fixtures.settleMessagesForTesting(&storage, &tmp, out[0].permit.binding, 1, false, null);
        try ModelOracle.submit(&storage, &tmp, peers[0], "during-preparation", 0);
        _ = try storage.dispatchWork(false, .fromFree(out.len, true));
        if (cold) storage.testingLane().ready.distrust();
        try std.testing.expectEqual(1, try storage.admitModels(.message, .{}, null, preparation, &out));
        try std.testing.expectEqualStrings(peers[0].slice(), &out[0].watch.?.session);
        try std.testing.expect(preparation.pending());
        try std.testing.expectEqualStrings(owner.slice(), &preparation.owner());
        const operation = if (reason == .floor) try store_testing.queryU64(&storage, "SELECT max(operation_id) FROM model_call WHERE session_ref=?1", .{owner.slice()}) else 0;
        var steps: usize = 0;
        while (preparation.pending()) : (steps += 1) {
            try std.testing.expect(steps < 128);
            try std.testing.expect(preparation.kind == kind);
            if (reason == .floor) {
                try std.testing.expect(preparation.floor != null);
                try std.testing.expectEqual(operation, preparation.floor_operation);
            } else {
                try std.testing.expect(preparation.phase != .idle);
                try std.testing.expectEqualStrings(owner.slice(), &preparation.read.session);
            }
            const generation = storage.commitGeneration();
            const ready = preparation.pendingReady();
            const advanced = try storage.advanceModelAdmissionReads(preparation);
            try std.testing.expectEqual(!ready, advanced);
            try std.testing.expectEqual(generation, storage.commitGeneration());
            if (advanced) continue;
            const count = try storage.admitModels(kind, .{}, null, preparation, &out);
            if (count == 0) {
                try std.testing.expect(preparation.pending());
                continue;
            }
            try std.testing.expect(steps > 0);
            try std.testing.expectEqual(1, count);
            try std.testing.expectEqualStrings(owner.slice(), &out[0].watch.?.session);
            try ModelOracle.checkBinding(&storage, out[0]);
            try std.testing.expect(!preparation.pending());
        }
    }

    fn ordered(reason: Reason, case: *store_testing.Case) !void {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var peers: [2 + 3 * 2]Session = undefined;
        var first: [peers.len]AttemptBinding = undefined;
        try ModelOracle.seed(&storage, &tmp, &peers, &first);
        const deferred = try pending(&storage, &tmp, reason);
        const kind: ModelAdmissionKind = if (reason == .floor) .tool_continuation else .message;
        try readyPeers(&storage, &tmp, kind, &peers, &first);
        var serial_tmp = std.testing.tmpDir(.{});
        defer serial_tmp.cleanup();
        var serial: Store = undefined;
        try store_testing.StoreFork.openForComparison(&.{ .engine = case.engine }, &storage, &tmp, &serial, &serial_tmp);
        defer serial.close() catch unreachable;
        var next: usize = 0;
        for (2..4) |width| {
            for (0..width) |position| {
                var members: [3]Session = undefined;
                for (members[0..width], 0..) |*member, i| {
                    member.* = if (i == position) deferred else peers[next];
                    if (i != position) next += 1;
                }
                var many: [3]Answer = @splat(.{ .verdict = .gone });
                var one: [3]Answer = @splat(.{ .verdict = .gone });
                const reconnects = if (case.rerun) store_testing.engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects else 0;
                try apply(&storage, kind, members[0..width], many[0..width], true, case.rerun);
                if (case.rerun) try std.testing.expect(store_testing.engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects > reconnects);
                try apply(&serial, kind, members[0..width], one[0..width], false, false);
                for (many[0..width], one[0..width], 0..) |actual, expected, i| {
                    if (i == position) {
                        try std.testing.expect(actual.verdict == .deferred and expected.verdict == .deferred);
                        const grouped = actual.verdict.deferred;
                        const single = expected.verdict.deferred;
                        switch (reason) {
                            .offer => {
                                try std.testing.expect(grouped == .offer and single == .offer);
                                try std.testing.expectEqualDeep(single.offer, grouped.offer);
                            },
                            .floor => {
                                try std.testing.expect(grouped == .floor and single == .floor);
                                try std.testing.expectEqual(single.floor, grouped.floor);
                            },
                            .pressure => {
                                try std.testing.expect(grouped == .pressure and single == .pressure);
                                try std.testing.expectEqualDeep(single.pressure.selection, grouped.pressure.selection);
                            },
                        }
                    } else {
                        try std.testing.expect(actual.verdict == .committed and expected.verdict == .committed);
                        try std.testing.expectEqualDeep(expected.verdict.committed.permit, actual.verdict.committed.permit);
                        try std.testing.expectEqualStrings(members[i].slice(), &actual.verdict.committed.watch.?.session);
                    }
                }
            }
        }
        try ModelOracle.expectSameStore(&serial, &storage);
    }
};

test "model admission oracle admits fifteen peers in one call while the oldest Session walks its paged floor" {
    try store_testing.forEachEngineWith(.{DeferredAdmission.Reason.floor}, DeferredAdmission.widePending);
}

test "model admission oracle admits fifteen peers in one call while the oldest Session weighs parts pressure" {
    try store_testing.forEachEngineWith(.{DeferredAdmission.Reason.pressure}, DeferredAdmission.widePending);
}

test "model admission oracle pairs and triples defer an offer in every position without changing serial admissions" {
    try store_testing.forEachEngineWith(.{DeferredAdmission.Reason.offer}, DeferredAdmission.ordered);
}

test "model admission oracle pairs and triples defer a floor in every position without changing serial admissions" {
    try store_testing.forEachEngineWith(.{DeferredAdmission.Reason.floor}, DeferredAdmission.ordered);
}

test "model admission oracle pairs and triples defer pressure in every position without changing serial admissions" {
    try store_testing.forEachEngineWith(.{DeferredAdmission.Reason.pressure}, DeferredAdmission.ordered);
}

test "model admission oracle refreshes a deleted oldest input when a live third Session commits ahead of a deferred offer" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var peers: [2]Session = undefined;
            var first: [2]AttemptBinding = undefined;
            try ModelOracle.seed(&storage, &tmp, &peers, &first);
            for (first) |binding| try shared_fixtures.settleMessagesForTesting(&storage, &tmp, binding, 1, false, null);
            try ModelOracle.submit(&storage, &tmp, peers[0], "stale", 0);
            const second = try DeferredAdmission.pending(&storage, &tmp, .offer);
            try ModelOracle.submit(&storage, &tmp, peers[1], "live", 0);
            _ = try storage.dispatchWork(false, .fromFree(3, true));
            try store_testing.handDelete(&storage, "DELETE FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{peers[0].slice()});
            storage.testingLane().hand_edits.left(store_testing.engineOf(storage.testingLane()).totalChanges());
            const mapped = try @import("../../os/pages.zig").Mapped(ModelOracle.Preparation).map();
            defer mapped.unmap();
            mapped.value.init();
            defer mapped.value.deinit();
            var out: [3]ModelOracle.Admission = undefined;
            try std.testing.expectEqual(1, try storage.admitModels(.message, .{}, null, mapped.value, &out));
            const live_first = std.mem.eql(u8, peers[1].slice(), &out[0].watch.?.session);
            if (!case.rerun) {
                try std.testing.expect(live_first);
                _ = try storage.dispatchWork(false, .fromFree(3, true));
                var picks: [3]ready_set.Pick = undefined;
                const remaining = storage.testingLane().ready.oldestModels(.of(storage.servedSet(), storage.connectionPauses()), .message, &picks);
                try std.testing.expectEqual(1, remaining.len);
                try std.testing.expectEqualStrings(second.slice(), &remaining[0].session);
            } else if (!live_first) try std.testing.expectEqualStrings(second.slice(), &out[0].watch.?.session);
            try std.testing.expectEqual(1, try storage.admitModels(.message, .{}, null, mapped.value, &out));
            try std.testing.expectEqualStrings(if (live_first) second.slice() else peers[1].slice(), &out[0].watch.?.session);
        }
    }.run);
}

const ModelOracle = struct {
    const Admission = model_admission_domain.AttemptAdmission;
    const Preparation = model_admission_domain.AdmissionPreparation;
    const max_width = 17;

    fn submit(storage: *Store, tmp: *std.testing.TmpDir, session: Session, prefix: []const u8, i: usize) !void {
        var buffer: [48]u8 = undefined;
        const key = try std.fmt.bufPrint(&buffer, "{s}-{d}", .{ prefix, i });
        try submitTestMessage(storage, tmp, key, key, session.slice(), key);
    }

    fn seed(storage: *Store, tmp: *std.testing.TmpDir, sessions: []Session, first: []AttemptBinding) !void {
        for (sessions, first, 0..) |*session, *binding, i| {
            var buffer: [32]u8 = undefined;
            session.* = try configureTestSessionAsk(storage, try std.fmt.bufPrint(&buffer, "model-config-{d}", .{i}));
            try submit(storage, tmp, session.*, "first", i);
            binding.* = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
        }
    }

    fn checkBinding(storage: *Store, admission: Admission) !void {
        const binding = admission.permit.binding;
        const session: []const u8 = &admission.watch.?.session;
        try std.testing.expectEqual(1, try store_testing.queryU64(
            storage,
            "SELECT count(*) FROM model_call m JOIN turn t ON t.operation_id=m.operation_id AND t.turn_id=m.turn_id AND t.session_ref=m.session_ref " ++
                "JOIN session_state s ON s.session_ref=m.session_ref WHERE m.session_ref=?1 AND m.operation_id=?2 AND m.turn_id=?3 " ++
                "AND m.attempt_ordinal=?4 AND m.admission_position+1=s.next_position AND s.offer_set=m.tool_set_id",
            .{ session, binding.operation_id, binding.turn_id, binding.attempt_ordinal },
        ));
    }

    const Progress = struct { prepared: bool = false, started: usize = 0, first: usize = 0, stayed_trusted: bool = false };

    fn drain(storage: *Store, kind: ModelAdmissionKind, out: []Admission, cap: usize) !Progress {
        _ = try storage.dispatchWork(kind == .open_turn_message, .fromFree(cap, true));
        var progress: Progress = .{};
        const mapped = try @import("../../os/pages.zig").Mapped(Preparation).map();
        defer mapped.unmap();
        const preparation = mapped.value;
        preparation.init();
        defer preparation.deinit();
        var done: usize = 0;
        var steps: usize = 0;
        while (done < out.len or preparation.pending()) : (steps += 1) {
            try std.testing.expect(steps < 128 and done < out.len);
            var view: TestingPage = undefined;
            var settings: HistoricalSettings = undefined;
            const batch = out[done..][0..@min(cap, out.len - done)];
            const ready = &storage.testingLane().ready;
            const rebuilds = ready.rebuilds;
            const count = try storage.admitModels(kind, .{}, .{ .view = view.pageFor(storage), .settings = &settings }, preparation, batch);
            const trusted = ready.trusted();
            if (steps == 0) progress.first = count;
            if (preparation.pending()) progress.prepared = true;
            try std.testing.expect(count <= batch.len and (count != 0 or preparation.pending()));
            for (batch[0..count], 0..) |admission, i| {
                if (admission.request_started) {
                    defer view.close();
                    progress.started += 1;
                    try std.testing.expectEqual(0, i);
                    try std.testing.expectEqualDeep(admission.permit.binding, view.page.binding);
                    try view.settings(&settings);
                }
                try checkBinding(storage, admission);
                for (out[0 .. done + i]) |earlier| try std.testing.expect(!std.mem.eql(u8, &earlier.watch.?.session, &admission.watch.?.session));
            }
            if (count == 16) {
                _ = try storage.dispatchWork(kind == .open_turn_message, .fromFree(cap, true));
                progress.stayed_trusted = trusted and ready.trusted() and rebuilds == ready.rebuilds;
            }
            done += count;
        }
        var extra: [1]Admission = undefined;
        try std.testing.expectEqual(0, try storage.admitModels(kind, .{}, null, preparation, &extra));
        try std.testing.expect(!preparation.pending());
        return progress;
    }

    fn expectSameStore(serial: *Store, grouped: *Store) !void {
        try std.testing.expectEqualSlices(u8, &try store_testing.logicalDigest(serial, false), &try store_testing.logicalDigest(grouped, false));
    }

    fn wide(case: *store_testing.Case) !void {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var sessions: [max_width]Session = undefined;
        var first: [max_width]AttemptBinding = undefined;
        try seed(&storage, &tmp, &sessions, &first);
        var positions: [max_width]u64 = undefined;
        for (sessions, first, &positions, 0..) |session, binding, *position, i| {
            const continuing = i % 2 != 0;
            if (continuing) try submit(&storage, &tmp, session, "join", i);
            try shared_fixtures.settleMessagesForTesting(&storage, &tmp, binding, 1, false, null);
            if (i == 0) {
                try store_testing.submitTestMessageBound(&storage, &tmp, "captured", "captured", session.slice(), "use the skills", .{
                    .skills = &.{ .{ .name = "first", .bytes = "first body" }, .{ .name = "second", .bytes = "second body" } },
                    .agents_md = &.{.{ .directory = "/repo", .text = "project instructions" }},
                });
            } else try submit(&storage, &tmp, session, "next", i);
            position.* = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{session.slice()});
        }
        var serial_tmp = std.testing.tmpDir(.{});
        defer serial_tmp.cleanup();
        var serial: Store = undefined;
        try store_testing.StoreFork.openForComparison(case, &storage, &tmp, &serial, &serial_tmp);
        defer serial.close() catch unreachable;
        var actual: [max_width]Admission = undefined;
        var expected: [max_width]Admission = undefined;
        _ = try storage.dispatchWork(false, .fromFree(max_width, true));
        const generation = storage.commitGeneration();
        const reconnects = if (case.engine == .mysql) store_testing.engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects else 0;
        const progress = try drain(&storage, .message, &actual, max_width);
        if (case.rerun) {
            try std.testing.expect(store_testing.engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects > reconnects);
        } else {
            try std.testing.expectEqual(16, progress.first);
            try std.testing.expect(progress.stayed_trusted);
            try std.testing.expectEqual(generation + 2, storage.commitGeneration());
            try std.testing.expectEqual(if (case.engine == .mysql) @as(usize, 2) else 0, progress.started);
        }
        _ = try drain(&serial, .message, &expected, 1);
        try expectSameStore(&serial, &storage);
        for (actual, expected, positions, sessions, 0..) |many, one, start, session, i| {
            try std.testing.expectEqualDeep(one.permit, many.permit);
            try std.testing.expectEqualDeep(one.watch.?.session, many.watch.?.session);
            try std.testing.expectEqualStrings(session.slice(), &many.watch.?.session);
            try std.testing.expectEqual(i % 2 != 0, many.permit.binding.turn_id == first[i].turn_id);
            const bound = 1 + i % 2;
            const projected = bound + @as(usize, if (i == 0) 3 else 0);
            try std.testing.expectEqual(start + projected, try store_testing.queryU64(&storage, "SELECT admission_position FROM model_call WHERE operation_id=?1", .{many.permit.binding.operation_id}));
            try std.testing.expectEqual(projected, try store_testing.queryU64(
                &storage,
                "SELECT count(DISTINCT session_position) FROM conversation_entry WHERE session_ref=?1 AND turn_id=?2 AND session_position>=?3 AND session_position<?4",
                .{ session.slice(), many.permit.binding.turn_id, start, start + projected },
            ));
            try std.testing.expectEqual(bound, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission a JOIN conversation_entry e ON e.source_admission_id=a.admission_id AND e.turn_id=a.turn_id WHERE a.session_ref=?1 AND a.turn_id=?2 AND e.session_position>=?3", .{ session.slice(), many.permit.binding.turn_id, start }));
        }
    }
};

test "model admission work stays bounded for one and sixteen Sessions with covered history" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(store_testing.HistoryStats)) |stats| {
                const small = try measure(case, stats, 10);
                const large = try measure(case, stats, store_testing.history_rows);
                const bounds: [2]store_testing.WorkBound = switch (case.engine) {
                    .sqlite => .{ .{ .ceiling = 5_500, .allowance = 256 }, .{ .ceiling = 60_000, .allowance = 1_024 } },
                    .mysql => .{ .{ .ceiling = 512, .allowance = 128 }, .{ .ceiling = 4_096, .allowance = 512 } },
                };
                for (bounds, small, large, [_][]const u8{ "single", "sixteen" }) |bound, a, b, name| try bound.check(case, stats, name, a, b);
            }
        }

        fn measure(case: *store_testing.Case, stats: store_testing.HistoryStats, history: usize) ![2]u64 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var sessions: [16]Session = undefined;
            var first: [16]AttemptBinding = undefined;
            try ModelOracle.seed(&storage, &tmp, &sessions, &first);
            try store_testing.HistoryStats.beforeSeed(&storage);
            defer store_testing.HistoryStats.restore(&storage);
            try store_testing.exec(&storage, "UPDATE model_call SET admission_position=100000 WHERE operation_id=?1", .{first[0].operation_id});
            try store_testing.exec(&storage, "UPDATE session_state SET next_position=100001 WHERE session_ref=?1", .{sessions[0].slice()});
            try store_testing.exec(&storage, failed_purpose_operations_sql, .{ history, first[0].operation_id });
            try store_testing.reloadIdentities(&storage);
            try stats.apply(&storage);
            for (first) |binding| try shared_fixtures.settleMessagesForTesting(&storage, &tmp, binding, 1, false, null);
            const mapped = try @import("../../os/pages.zig").Mapped(ModelOracle.Preparation).map();
            defer mapped.unmap();
            const preparation = mapped.value;
            preparation.init();
            defer preparation.deinit();
            storage.testing_oracles = false;
            var work: [2]u64 = undefined;
            for ([_]usize{ 16, 1, 16 }, 0..) |width, pass| {
                var out: [16]ModelOracle.Admission = undefined;
                for (sessions[0..width], 0..) |session, i| try ModelOracle.submit(&storage, &tmp, session, "bounded", 16 * pass + i);
                _ = try storage.dispatchWork(false, .fromFree(width, true));
                var done: usize = 0;
                var cost: u64 = 0;
                var calls: usize = 0;
                while (done < width) : (calls += 1) {
                    try std.testing.expect(calls < 128);
                    var counter: store_testing.ReadWork = .{};
                    try counter.begin(case, &storage);
                    defer counter.cancel();
                    const count = try storage.admitModels(.message, .{}, null, preparation, out[done..width]);
                    cost += try counter.finish();
                    try std.testing.expect(count != 0 or preparation.pending());
                    if (!case.rerun) try std.testing.expectEqual(width, count);
                    done += count;
                }
                try std.testing.expectEqual(width, done);
                try std.testing.expect(!preparation.pending());
                if (pass != 0) work[pass - 1] = cost;
                for (out[0..done]) |admitted| {
                    try ModelOracle.checkBinding(&storage, admitted);
                    if (pass != 2) try shared_fixtures.settleMessagesForTesting(&storage, &tmp, admitted.permit.binding, 1, false, null);
                }
            }
            return work;
        }
    }.run);
}

fn MeasuredWrite(comptime S: type) type {
    return struct {
        const Self = @This();
        pub const Guards = model_admission_domain.AdmitModel.Guards;
        rows: S.Args.Buffer = .{},
        expected: u64,

        pub fn step(self: *Self, r: anytype, _: u32) !shared_fixtures.TestingAsk {
            r.writeCount(S, self.rows.args(), self.expected);
            return .commit;
        }

        fn write(lane: *store_core.Lane, self: *Self) !void {
            const entry = try store_core.enter(lane, .none);
            defer entry.release();
            var sessions = self.rows.args().sessions();
            while (sessions.next()) |session| try shared_fixtures.touchForTesting(lane.host, &session);
            return entry.finish(store_core.Ordinary.none, shared_fixtures.TestingScript(Self).run(&entry, self));
        }

        fn measure(case: *const store_testing.Case, storage: *Store, row: S.Args.Row) !u64 {
            return measureCount(case, storage, row, 1);
        }

        fn measureCount(case: *const store_testing.Case, storage: *Store, row: S.Args.Row, expected: u64) !u64 {
            return measureRows(case, storage, &.{row}, expected);
        }

        fn measureRows(case: *const store_testing.Case, storage: *Store, rows: []const S.Args.Row, expected: u64) !u64 {
            var self: Self = .{ .expected = expected };
            for (rows) |row| self.rows.add(row);
            var work: store_testing.ReadWork = .{};
            try work.begin(case, storage);
            defer work.cancel();
            try storage.queue().write(write, storage.testingLane(), .{&self});
            const reads = try work.finish();
            return if (case.rerun) try std.math.divCeil(u64, reads, 2) else reads;
        }
    };
}

const projection_sequence = "WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i<?1) ";

fn seedProjectionRows(storage: *Store, session: []const u8, turn: u64, first: u64, count: u64) !void {
    try store_testing.withoutForeignKeys(storage, "INSERT INTO admission(admission_id,session_ref,command_key,turn_id,content_id,admission_position,admitted_at,source_kind) " ++ projection_sequence ++
        "SELECT ?2+i-1,?3,?2+i,?4,instructions_content_id,100+i,1,1 FROM seq JOIN session s ON s.session_ref=?3", .{ count, first, session, turn });
    try store_testing.withoutForeignKeys(storage, "INSERT INTO session_revision(session_ref,revision,command_key,workspace,provider,codec,codec_options,model,instructions_content_id,instructions_updated,tool_set_id,permission_mode,compaction_trigger) " ++ projection_sequence ++
        "SELECT session_ref,i+1,?2+i,workspace,provider,codec,codec_options,model,instructions_content_id,1,tool_set_id,permission_mode,compaction_trigger FROM seq JOIN session_revision r ON r.session_ref=?3 AND r.revision=1", .{ count, first, session });
    try store_testing.exec(storage, "INSERT INTO context_capture(session_ref,sequence,kind,directory,directory_digest,content_id,recorded_at) " ++ projection_sequence ++
        "SELECT ?2,i,'agents_md','/repo',zeroblob(32),instructions_content_id,1 FROM seq JOIN session s ON s.session_ref=?2", .{ count, session });
}

test "model projection work grows with new entries and ignores another Session's batch" {
    try store_testing.forEachEngine(struct {
        const Probe = model_admission_domain.Probe;
        const Costs = struct { messages: u64, instructions: u64, captures: u64 };
        const Batch = struct { session: change_ring.Id, turn: u64, first: u64, count: u64 };

        fn run(case: *store_testing.Case) !void {
            const flat: store_testing.WorkBound = switch (case.engine) {
                .sqlite => .{ .ceiling = 4000, .allowance = 256 },
                .mysql => .{ .ceiling = 500, .allowance = 128 },
            };
            const per_entry: u64 = if (case.engine == .sqlite) 512 else 64;
            var baseline: Costs = undefined;
            for ([_]u64{ 1, 32, 512 }) |n| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const fixed = try seed(&storage, &tmp, "fixed", 1000, 1);
                const growing = try seed(&storage, &tmp, "growing", 2000, n);
                const stats = store_testing.HistoryStats.analyzed;
                try stats.apply(&storage);
                storage.testing_oracles = false;
                const batch = try project(case, &storage, growing);
                const single = try project(case, &storage, fixed);
                if (n == 1) baseline = single;
                const linear: store_testing.WorkBound = .{ .ceiling = flat.ceiling + per_entry * n, .allowance = flat.allowance + per_entry * n };
                inline for (@typeInfo(Costs).@"struct".field_names) |name| {
                    try flat.check(case, stats, name, @field(baseline, name), @field(single, name));
                    try linear.check(case, stats, name, @field(baseline, name), @field(batch, name));
                }
            }
        }

        fn seed(storage: *Store, tmp: *std.testing.TmpDir, comptime key: []const u8, first: u64, count: u64) !Batch {
            const session = try configureTestSession(storage, key ++ "-config");
            try submitTestMessage(storage, tmp, key, key, session.slice(), "start");
            const initial = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try seedProjectionRows(storage, session.slice(), initial.turn_id, first, count);
            return .{ .session = session.slice()[0..change_ring.id_bytes].*, .turn = initial.turn_id, .first = first, .count = count };
        }

        fn project(case: *store_testing.Case, storage: *Store, batch: Batch) !Costs {
            const n = batch.count;
            const messages = try MeasuredWrite(Probe.messages).measureCount(case, storage, .{ .session = batch.session, .turn_id = batch.turn, .position_base = 1000, .first_admission = batch.first }, n);
            const instructions = try MeasuredWrite(Probe.instructions).measureCount(case, storage, .{ .session = batch.session, .turn_id = batch.turn, .position_base = 1000 + n, .revision = n + 1 }, n);
            const captures = try MeasuredWrite(Probe.captures).measureCount(case, storage, .{ .session = batch.session, .turn_id = batch.turn, .position_base = 1000 + 2 * n }, n);
            return .{ .messages = messages, .instructions = instructions, .captures = captures };
        }
    }.run);
}

test "model projection partitions one write across Sessions with prior turns and uneven skills" {
    try store_testing.forEachEngine(struct {
        const Probe = model_admission_domain.Probe;
        const Costs = struct { messages: u64, skills: u64, instructions: u64, captures: u64 };
        const Batch = struct {
            session: change_ring.Id,
            turn: u64,
            first: u64,
            count: u64,
            ordinal: u64,
            position: u64,

            fn prepare(storage: *Store, tmp: *std.testing.TmpDir, comptime key: []const u8, first: u64, count: u64, previous: usize) !Batch {
                const session = try configureTestSession(storage, key ++ "-config");
                for (0..previous) |i| {
                    var buffer: [64]u8 = undefined;
                    const name = try std.fmt.bufPrint(&buffer, "{s}-{d}", .{ key, i });
                    try submitTestMessage(storage, tmp, name, name, session.slice(), "earlier");
                    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try shared_fixtures.settleMessagesForTesting(storage, tmp, binding, 1, false, null);
                }
                try submitTestMessage(storage, tmp, key, key, session.slice(), "current");
                const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                return .{
                    .session = session.slice()[0..change_ring.id_bytes].*,
                    .turn = current.turn_id,
                    .first = first,
                    .count = count,
                    .ordinal = try store_testing.queryU64(storage, "SELECT max(entry_ordinal) FROM conversation_entry WHERE session_ref=?1", .{session.slice()}),
                    .position = try store_testing.queryU64(storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{session.slice()}),
                };
            }

            const skill_sequence = projection_sequence ++ ", skills(p) AS (SELECT 1 UNION ALL SELECT 2) ";

            fn seed(batch: Batch, storage: *Store) !void {
                try seedProjectionRows(storage, &batch.session, batch.turn, batch.first, batch.count);
                try store_testing.exec(storage, "INSERT INTO context_capture(session_ref,sequence,kind,admission_id,position,name,content_id,recorded_at) " ++ skill_sequence ++
                    "SELECT ?2,?1+i+p-1,'skill',?3+i-1,p,CASE p WHEN 1 THEN 'first' ELSE 'second' END,instructions_content_id,1 " ++
                    "FROM seq CROSS JOIN skills JOIN session s ON s.session_ref=?2 WHERE i%2=1", .{ batch.count, &batch.session, batch.first });
            }

            fn skillCount(batch: Batch) u64 {
                return 2 * ((batch.count + 1) / 2);
            }

            fn instructionOffset(batch: Batch) u64 {
                return 2 * batch.count + batch.skillCount();
            }

            fn verify(batch: Batch, storage: *Store) !void {
                inline for (.{
                    .{ "source_capture_sequence=i", "i-1", 0, 5 },
                    .{ "source_admission_id=?7+i-1", "2*i-1-i%2", batch.count, 1 },
                    .{ "source_revision=i+1", "i-1", batch.instructionOffset(), 2 },
                }) |check| {
                    const sql = projection_sequence ++ "SELECT count(*) FROM seq JOIN conversation_entry e ON e.session_ref=?2 AND e.turn_id=?3 AND e.entry_kind=?4 " ++
                        "AND e.entry_ordinal=?5+" ++ check[1] ++ " AND e.session_position=?6+" ++ check[1] ++ " AND e." ++ check[0];
                    const args = .{ batch.count, &batch.session, batch.turn, @as(u64, check[3]), batch.ordinal + 1 + check[2], batch.position + check[2] };
                    try std.testing.expectEqual(batch.count, try store_testing.queryU64(storage, sql, if (check[3] == 1) args ++ .{batch.first} else args));
                }
                const skills = try store_testing.queryU64(storage, skill_sequence ++
                    "SELECT count(*) FROM seq CROSS JOIN skills JOIN conversation_entry e " ++
                    "ON e.session_ref=?2 AND e.turn_id=?3 AND e.entry_kind=4 AND e.source_skill_admission_id=?4+i-1 AND e.source_skill_position=p " ++
                    "AND e.entry_ordinal=?5+2*(i-1)+p AND e.session_position=?6+2*(i-1)+p WHERE i%2=1", .{
                    batch.count, &batch.session, batch.turn, batch.first, batch.ordinal + 1 + batch.count, batch.position + batch.count,
                });
                try std.testing.expectEqual(batch.skillCount(), skills);
            }
        };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(store_testing.HistoryStats)) |stats| {
                var baseline: Costs = undefined;
                for ([_]u64{ 1, 32, 512 }) |n| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const a = try Batch.prepare(&storage, &tmp, "fixed", 1000, 3, 2);
                    const b = try Batch.prepare(&storage, &tmp, "growing", 2000, n, 1);
                    try std.testing.expect(a.ordinal != b.ordinal and a.position != b.position);
                    try store_testing.HistoryStats.beforeSeed(&storage);
                    defer store_testing.HistoryStats.restore(&storage);
                    try a.seed(&storage);
                    try b.seed(&storage);
                    try stats.apply(&storage);
                    storage.testing_oracles = false;
                    const total = a.count + b.count;
                    const costs: Costs = .{
                        .captures = try MeasuredWrite(Probe.captures).measureRows(case, &storage, &.{
                            .{ .session = a.session, .turn_id = a.turn, .position_base = a.position },
                            .{ .session = b.session, .turn_id = b.turn, .position_base = b.position },
                        }, total),
                        .messages = try MeasuredWrite(Probe.messages).measureRows(case, &storage, &.{
                            .{ .session = a.session, .turn_id = a.turn, .position_base = a.position + a.count, .first_admission = a.first },
                            .{ .session = b.session, .turn_id = b.turn, .position_base = b.position + b.count, .first_admission = b.first },
                        }, total),
                        .skills = try MeasuredWrite(Probe.skills).measureRows(case, &storage, &.{
                            .{ .session = a.session, .turn_id = a.turn, .first_admission = a.first },
                            .{ .session = b.session, .turn_id = b.turn, .first_admission = b.first },
                        }, a.skillCount() + b.skillCount()),
                        .instructions = try MeasuredWrite(Probe.instructions).measureRows(case, &storage, &.{
                            .{ .session = a.session, .turn_id = a.turn, .position_base = a.position + a.instructionOffset(), .revision = a.count + 1 },
                            .{ .session = b.session, .turn_id = b.turn, .position_base = b.position + b.instructionOffset(), .revision = b.count + 1 },
                        }, total),
                    };
                    try a.verify(&storage);
                    try b.verify(&storage);
                    if (n == 1) baseline = costs;
                    const bound: store_testing.WorkBound = switch (case.engine) {
                        .sqlite => .{ .ceiling = 6000 + 512 * total, .allowance = 512 * n },
                        .mysql => .{ .ceiling = 1000 + 64 * total, .allowance = 64 * n },
                    };
                    inline for (@typeInfo(Costs).@"struct".field_names) |name| {
                        try bound.check(case, stats, "batch " ++ name, @field(baseline, name), @field(costs, name));
                    }
                }
            }
        }
    }.run);
}

test "model admission work for pressure and effort stays within the history budget" {
    try store_testing.forEachEngine(struct {
        const Pressure = MeasuredWrite(model_admission_domain.Probe.pressure);
        const Derive = MeasuredWrite(model_admission_domain.Probe.derive);
        const Costs = struct { calls: u64, covered: u64, anchor: u64, missing: u64, derive: u64 };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(store_testing.HistoryStats)) |stats| {
                const small = try measure(case, stats, 10);
                const large = try measure(case, stats, store_testing.history_rows);
                const flat: store_testing.WorkBound = switch (case.engine) {
                    .sqlite => .{ .ceiling = 1_600, .allowance = 128 },
                    .mysql => .{ .ceiling = 1_200, .allowance = 128 },
                };
                const per_item: u64 = switch (case.engine) {
                    .sqlite => 70,
                    .mysql => 12,
                };
                const linear: store_testing.WorkBound = .{
                    .ceiling = flat.ceiling + per_item * store_testing.history_rows,
                    .allowance = flat.allowance + per_item * (store_testing.history_rows - 10),
                };
                try flat.check(case, stats, "calls", small.calls, large.calls);
                const covered: store_testing.WorkBound = switch (case.engine) {
                    .sqlite => flat,
                    .mysql => .{ .ceiling = flat.ceiling + 4 * store_testing.history_rows, .allowance = flat.allowance + 4 * (store_testing.history_rows - 10) },
                };
                try covered.check(case, stats, "covered", small.covered, large.covered);
                try linear.check(case, stats, "anchor", small.anchor, large.anchor);
                try linear.check(case, stats, "missing", small.missing, large.missing);
                try flat.check(case, stats, "derive", small.derive, large.derive);
            }
        }

        fn measure(case: *store_testing.Case, stats: store_testing.HistoryStats, n: u64) !Costs {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "bytes-config");
            const id = session.slice()[0..change_ring.id_bytes].*;
            try submitTestMessage(&storage, &tmp, "bytes-input", "input", session.slice(), "data");
            const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            const tool_set = try store_testing.queryU64(&storage, "SELECT tool_set_id FROM model_call", .{});
            const content = try store_testing.queryU64(&storage, "SELECT content_id FROM admission", .{});
            const bytes = try store_testing.queryU64(&storage, "SELECT byte_length FROM content WHERE content_id=?1", .{content});
            try std.testing.expect(bytes > 0);
            try store_testing.HistoryStats.beforeSeed(&storage);
            defer store_testing.HistoryStats.restore(&storage);
            try store_testing.exec(&storage, "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,output_reservation,attempt_ordinal,resolution_code,resolved_at,tool_set_id,context_window) " ++
                "WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i<?1) " ++
                "SELECT i+100,?2,?3,1,1,100+2*i,i=?1,0,1,CASE WHEN i=?1 THEN 'compacted' ELSE 'answer' END,1,?4,10000 FROM seq", .{ n, first.turn_id, session.slice(), tool_set });
            try stats.apply(&storage);
            storage.testing_oracles = false;
            const frontier = 100 + 2 * n;
            var row: model_admission_domain.Probe.pressure.Args.Row = .{ .session = id, .covered = frontier, .frontier = frontier, .results = frontier, .first = 1, .cutoff = 1, .uncovered = 0 };
            _ = try Pressure.measure(case, &storage, row);
            const calls = try Pressure.measure(case, &storage, row);
            try store_testing.exec(&storage, "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,extras_content_id,part_count) " ++
                "SELECT operation_id,0,session_ref,admission_position+1,CASE WHEN purpose=1 THEN 4 ELSE 1 END,1,zeroblob(32),0,?1,0 FROM model_call WHERE operation_id>100", .{content});
            try stats.apply(&storage);
            row.uncovered = bytes;
            _ = try Pressure.measure(case, &storage, row);
            const covered = try Pressure.measure(case, &storage, row);
            row.covered = 100;
            const anchor = try Pressure.measure(case, &storage, row);
            row.frontier = 0;
            row.uncovered = bytes * n;
            const missing = try Pressure.measure(case, &storage, row);
            try store_testing.exec(&storage, "UPDATE session_state SET context_base_operation=?1,context_base_position=?2,next_position=?3", .{ n + 100, frontier, frontier + 2 });
            var insertion: model_admission_domain.Probe.derive.Args.Row = .{
                .session = id,
                .operation_id = n + 101,
                .turn_id = first.turn_id,
                .position = frontier + 2,
                .revision = 1,
                .cutoff = 1,
                .compaction = false,
                .compaction_trigger = null,
                .output_reservation = 0,
                .reasoning_effort = .low,
                .history_floor = null,
                .history_level = null,
                .history_dropped = null,
                .tool_set_id = tool_set,
                .context_window = 10000,
                .output_limit = 1000,
                .import_ordinal = null,
            };
            _ = try Derive.measure(case, &storage, insertion);
            insertion.operation_id += 1;
            insertion.position += 1;
            const derive = try Derive.measure(case, &storage, insertion);
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND previous_reasoning_effort='low' AND coalesce(starting_effort,'')=coalesce((SELECT reasoning_effort FROM model_call ORDER BY admission_position LIMIT 1),'')", .{insertion.operation_id}));
            return .{ .calls = calls, .covered = covered, .anchor = anchor, .missing = missing, .derive = derive };
        }
    }.run);
}

test "catalog provider lookup is byte exact for live, configured and unknown connections" {
    try store_testing.forEachEngine(struct {
        const lookup = @import("../rsql.zig").Read(.{
            .sql = "SELECT @catalog_provider(@operand(session.provider,?1)) AS catalog_provider FROM store WHERE slot=1",
            .Args = struct { name: []const u8 },
            .Row = struct { catalog_provider: ?protocol.Bounded(@import("../../model_catalog.zig").max_provider_bytes) },
            .cardinality = .one,
        });

        fn run(case: *store_testing.Case) !void {
            const policy = @import("configuration.zig").catalogPolicy;
            const key = "Work.ai/Lab'\"\\";
            const configured = [_]@import("../../connection.zig").Connections.Entry{
                .{ .value = policy("openai", null), .document = .empty },
                .{ .value = policy("offline-1", key), .document = .empty },
            };
            var routes = protocol.servedBuiltIns(.endpoint);
            routes.configured = &configured;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = routes });
            defer storage.close() catch unreachable;
            const entry = try store_core.enter(storage.testingLane(), .none);
            defer entry.release();
            var a: reads_domain.EdgeReadAccess = .open(&entry);
            defer a.deinit();
            const names = [_][]const u8{ "offline-1", "codex", "openai", "unknown", "Codex", "códex", "codex ", "codex\x00", "'\"" };
            var results: [names.len]lookup.Result = undefined;
            for (names, &results) |name, *result| a.read(lookup, .{ .name = name }, result);
            try a.run();
            try std.testing.expectEqualStrings(key, results[0].catalog_provider.?.slice());
            try std.testing.expectEqualStrings("openai", results[1].catalog_provider.?.slice());
            for (results[2..]) |row| try std.testing.expect(row.catalog_provider == null);
        }
    }.run);
}

test "mixed admission freezes the selected provider and model limits on first and later turns" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const defaults = @import("../../product_defaults.zig");
            const policy = @import("configuration.zig").catalogPolicy;
            const work = policy("work-1", "Work.ai/Lab");
            const gateway = policy("openai", null);
            const mapped = policy("codex", "openai");
            var routes: protocol.Served = .{};
            try routes.put(protocol.servedEntry(.chatgpt, .endpoint));
            for ([_]*const @import("../../connection.zig").Connection{ &work, &gateway, &mapped }) |entry| {
                try routes.put(.{ .name = entry.name, .label = .{}, .route = .endpoint, .formats = .{ .policy = entry } });
            }
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = routes });
            defer storage.close() catch unreachable;
            try storage.saveModelFacts(&.{
                .{ .provider = "Work.ai/Lab", .id = "Shared/v1", .context_window = 500000, .output_limit = 5100, .efforts = .initOne(.medium) },
                .{ .provider = "Work.ai/Lab", .id = "shared/v1", .context_window = 600000, .output_limit = 6200, .efforts = .initOne(.high) },
                .{ .provider = "openai", .id = "gpt-5.5", .context_window = 1000000, .output_limit = 7500, .efforts = .initOne(.low) },
                .{ .provider = "openai", .id = "shared/v1", .context_window = 400000, .output_limit = 4300, .efforts = .initOne(.low) },
                .{ .provider = "work.ai/Lab", .id = "shared/v1", .context_window = 100, .output_limit = 90, .efforts = .{} },
            }, null, null);
            const rows = [_]struct { name: []const u8, model: []const u8, effort: protocol.ReasoningEffort, window: u64, output: u32, trigger: ?u64 = null }{
                .{ .name = "chatgpt", .model = "shared/v1", .effort = .low, .window = 400000, .output = 4300 },
                .{ .name = "work-1", .model = "Shared/v1", .effort = .medium, .window = 500000, .output = 5100 },
                .{ .name = "work-1", .model = "shared/v1", .effort = .high, .window = 600000, .output = 6200 },
                .{ .name = "openai", .model = "shared/v1", .effort = .low, .window = defaults.unlisted_context_window, .output = defaults.unlisted_output_limit },
                .{ .name = "codex", .model = "gpt-5.5", .effort = .low, .window = 1000000, .output = 7500, .trigger = 900000 },
                .{ .name = "chatgpt", .model = "gpt-5.5", .effort = .low, .window = 1000000, .output = 7500, .trigger = 244800 },
            };
            var sessions: [rows.len]Session = undefined;
            var cwd: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &cwd);
            for (rows, &sessions, 0..) |row, *session, i| {
                var key: [32]u8 = undefined;
                var create = try completeConfiguration(try std.fmt.bufPrint(&key, "mixed-config-{d}", .{i}), "", workspace, row.model);
                try create.configuration.provider.value.set(row.name);
                create.configuration.compaction_trigger.state = .omitted;
                create.configuration.reasoning_effort.state = .omitted;
                session.* = (try storage.configure(&create, .{})).accepted.session;
                const saved = try storage.inspectSessionForTesting(session.slice());
                try std.testing.expectEqual(row.effort, saved.reasoning_effort.?);
                if (row.trigger) |trigger| try std.testing.expectEqual(trigger, saved.compaction_trigger.?);
            }
            for (0..2) |pass| {
                for (sessions, 0..) |session, i| try ModelOracle.submit(&storage, &tmp, session, "mixed-turn", pass * rows.len + i);
                var admitted: [rows.len]ModelOracle.Admission = undefined;
                const progress = try ModelOracle.drain(&storage, .message, &admitted, rows.len);
                if (pass == 1 and !case.rerun) try std.testing.expectEqual(rows.len, progress.first);
                for (admitted, sessions, rows) |admission, session, row| {
                    const binding = admission.permit.binding;
                    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND session_ref=?2 AND context_window=?3 AND output_limit=?4", .{ binding.operation_id, session.slice(), row.window, row.output }));
                    if (pass == 0) try shared_fixtures.settleMessagesForTesting(&storage, &tmp, binding, 1, false, null);
                }
            }
        }
    }.run);
}

test "model admission oracle commits sixteen then one in serial order with contiguous message positions" {
    try store_testing.forEachEngine(ModelOracle.wide);
}

const ModelPlanTrial = struct {
    const transition = @import("../transition.zig");
    const T = model_admission_domain.AdmitModel;
    const Plan = transition.Plan(T);
    const Removal = enum { admission, state };
    const State = enum { ready, peer, stopped };

    storage: *Store,
    removal: ?Removal = null,
    victim: usize = 0,
    widths: [4]usize = @splat(0),
    attempts: usize = 0,

    fn afterRead(context: *anyopaque, inputs: []const T.Input) !void {
        const trial: *ModelPlanTrial = @ptrCast(@alignCast(context));
        if (trial.attempts == trial.widths.len) return error.TooManyGroupRetries;
        trial.widths[trial.attempts] = inputs.len;
        trial.attempts += 1;
        const removal = trial.removal orelse return;
        trial.removal = null;
        const session: []const u8 = &inputs[trial.victim].session;
        switch (removal) {
            .admission => try store_testing.handDelete(trial.storage, "DELETE FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{session}),
            .state => try store_testing.handDelete(trial.storage, "DELETE FROM session_state WHERE session_ref=?1", .{session}),
        }
    }

    fn held(lane: *store_core.Lane, trial: *ModelPlanTrial, inputs: []const T.Input, answers: []Plan.Answer) !transition.Selection {
        return transition.applyGroup(lane, T, inputs, answers, .{ .testing = .{ .context = trial, .afterRead = afterRead } });
    }

    fn apply(trial: *ModelPlanTrial, inputs: []const T.Input, answers: []Plan.Answer) !transition.Selection {
        return trial.storage.queue().write(held, trial.storage.testingLane(), .{ trial, inputs, answers });
    }

    fn input(storage: *Store, session: Session, id: u64, context: *T.Context) T.Input {
        return T.input(storage.testingLane(), .message, session.slice()[0..change_ring.id_bytes].*, id, null, context);
    }

    fn removeBetween(removal: Removal, victim: usize, case: *store_testing.Case) !void {
        if (case.rerun) return;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var sessions: [2]Session = undefined;
        var first: [2]AttemptBinding = undefined;
        try ModelOracle.seed(&storage, &tmp, &sessions, &first);
        var contexts: [2]T.Context = undefined;
        var inputs: [2]T.Input = undefined;
        for (sessions, first, &inputs, 0..) |session, binding, *member, i| {
            try shared_fixtures.settleMessagesForTesting(&storage, &tmp, binding, 1, false, null);
            try ModelOracle.submit(&storage, &tmp, session, "waiting", i);
            member.* = input(&storage, session, i + 1, &contexts[i]);
        }
        var answers: [2]Plan.Answer = @splat(.{ .verdict = .gone });
        var trial: ModelPlanTrial = .{ .storage = &storage, .removal = removal, .victim = victim };
        const selected = try trial.apply(&inputs, &answers);
        try std.testing.expectEqualSlices(usize, &.{ 2, 1 }, trial.widths[0..trial.attempts]);
        try std.testing.expectEqualSlices(usize, &.{0}, selected.slice());
        if (victim == 0) {
            try std.testing.expect(answers[0].verdict == .gone);
            try std.testing.expectEqual(2, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
            try std.testing.expectEqual(1, (try trial.apply(inputs[1..], answers[1..])).len);
        } else try std.testing.expect(answers[1].verdict == .gone);
        const survivor = answers[1 - victim].verdict.committed;
        try ModelOracle.checkBinding(&storage, survivor);
        try std.testing.expectEqualStrings(sessions[1 - victim].slice(), &survivor.watch.?.session);
        try std.testing.expectEqual(first[1].operation_id + 1, survivor.permit.binding.operation_id);
        try std.testing.expectEqual(3, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
    }

    fn single(storage: *Store, session: Session, id: u64) !Plan.Answer {
        var context: T.Context = undefined;
        const member = input(storage, session, id, &context);
        var answer: [1]Plan.Answer = .{.{ .verdict = .gone }};
        var trial: ModelPlanTrial = .{ .storage = storage };
        try std.testing.expectEqual(1, (try trial.apply(&.{member}, &answer)).len);
        return answer[0];
    }

    fn permutations(width: usize, case: *store_testing.Case) !void {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var sessions: [3]Session = undefined;
        var first: [3]AttemptBinding = undefined;
        try ModelOracle.seed(&storage, &tmp, &sessions, &first);
        for (sessions, first, 0..) |session, binding, i| {
            try shared_fixtures.settleMessagesForTesting(&storage, &tmp, binding, 1, false, null);
            if (i == @backingInt(State.stopped)) try ModelOracle.submit(&storage, &tmp, session, "waiting", i);
        }
        var serial_tmp = std.testing.tmpDir(.{});
        defer serial_tmp.cleanup();
        var serial: Store = undefined;
        try store_testing.StoreFork.openForComparison(&.{ .engine = case.engine }, &storage, &tmp, &serial, &serial_tmp);
        defer serial.close() catch unreachable;
        var stop = try completeSessionStop("picked-local-stop", sessions[@backingInt(State.stopped)].slice());
        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
        try std.testing.expect(serial.stopSession(&stop, .{}) == .accepted);
        try store_core.reloadIdentitiesForTesting(storage.testingLane());
        try store_core.reloadIdentitiesForTesting(serial.testingLane());
        const states = std.enums.values(State);
        for (0..std.math.pow(usize, states.len, width)) |code| {
            var contexts: [3]T.Context = undefined;
            var inputs: [3]T.Input = undefined;
            var expected: [3]usize = undefined;
            var count: usize = 0;
            var seen: std.EnumSet(State) = .empty;
            var digits = code;
            var members: [3]State = undefined;
            for (inputs[0..width], 0..) |*member, i| {
                const state = states[digits % states.len];
                digits /= states.len;
                members[i] = state;
                const session = sessions[@backingInt(state)];
                member.* = input(&storage, session, i + 1, &contexts[i]);
                if (seen.contains(state)) continue;
                seen.insert(state);
                expected[count] = i;
                count += 1;
                if (state != .stopped) {
                    try ModelOracle.submit(&storage, &tmp, session, @tagName(state), code);
                    try ModelOracle.submit(&serial, &serial_tmp, session, @tagName(state), code);
                }
            }
            var answers: [3]Plan.Answer = @splat(.{ .verdict = .gone });
            var trial: ModelPlanTrial = .{ .storage = &storage };
            const selected = try trial.apply(inputs[0..width], &answers);
            try std.testing.expectEqualSlices(usize, expected[0..count], selected.slice());
            if (case.rerun and (seen.contains(.ready) or seen.contains(.peer))) {
                try std.testing.expectEqualSlices(usize, &.{ count, count }, trial.widths[0..trial.attempts]);
            }
            for (members[0..width], 0..) |state, i| {
                if (std.mem.indexOfScalar(usize, expected[0..count], i) == null) {
                    try std.testing.expect(answers[i].verdict == .gone);
                    continue;
                }
                const session = sessions[@backingInt(state)];
                const one = try single(&serial, session, i + 1);
                const many = answers[i].verdict;
                try std.testing.expectEqual(std.meta.activeTag(one.verdict), std.meta.activeTag(many));
                switch (state) {
                    .ready, .peer => {
                        try std.testing.expect(many == .committed);
                        try ModelOracle.checkBinding(&storage, many.committed);
                        try std.testing.expectEqualDeep(one.verdict.committed.permit, many.committed.permit);
                        try std.testing.expectEqualDeep(one.verdict.committed.watch.?.session, many.committed.watch.?.session);
                    },
                    .stopped => try std.testing.expect(many == .gone or many == .declined),
                }
            }
            try ModelOracle.expectSameStore(&serial, &storage);
            for (answers[0..width]) |answer| {
                if (answer.verdict != .committed) continue;
                const binding = answer.verdict.committed.permit.binding;
                try shared_fixtures.settleMessagesForTesting(&storage, &tmp, binding, 1, false, null);
                try shared_fixtures.settleMessagesForTesting(&serial, &serial_tmp, binding, 1, false, null);
            }
        }
    }
};

test "model admission oracle pairs match serial admission with ready, stopped and repeated Sessions" {
    try store_testing.forEachEngineWith(.{@as(usize, 2)}, ModelPlanTrial.permutations);
}

test "model admission oracle triples match serial admission with ready, stopped and repeated Sessions" {
    try store_testing.forEachEngineWith(.{@as(usize, 3)}, ModelPlanTrial.permutations);
}

test "model admission oracle retries the oldest when either Session head or admission vanishes after the read" {
    for (std.enums.values(ModelPlanTrial.Removal)) |removal| {
        for (0..2) |victim| try store_testing.forEachEngineWith(.{ removal, victim }, ModelPlanTrial.removeBetween);
    }
}

test "model admission oracle keeps open Turn messages and tool continuations on their own Turns" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var sessions: [3]Session = undefined;
            var first: [3]AttemptBinding = undefined;
            try ModelOracle.seed(&storage, &tmp, &sessions, &first);
            for (sessions, first, 0..) |session, binding, i| {
                try ModelOracle.submit(&storage, &tmp, session, "join", i);
                try shared_fixtures.settleMessagesForTesting(&storage, &tmp, binding, 1, false, null);
            }
            try store_testing.exec(&storage, "UPDATE session_state SET effort_binding=NULL WHERE session_ref=?1", .{sessions[0].slice()});
            try std.testing.expectEqual(2, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_state WHERE effort_binding IS NOT NULL", .{}));
            var joined: [3]ModelOracle.Admission = undefined;
            const progress = try ModelOracle.drain(&storage, .open_turn_message, &joined, 2);
            if (!case.rerun) try std.testing.expectEqual(2, progress.first);
            try std.testing.expectEqual(3, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_state WHERE effort_binding IS NOT NULL", .{}));
            for (first, joined) |binding, admission| {
                try std.testing.expectEqual(binding.turn_id, admission.permit.binding.turn_id);
                try settleCallsForTesting(&storage, &tmp, admission.permit.binding, "unknown-call", &.{.{
                    .item_id = "item",
                    .name = "unknown",
                    .encoded_call_id = "call",
                    .decoded_call_id = "call",
                    .encoded_arguments = "{}",
                    .decoded_arguments = "{}",
                }});
            }
            var continued: [3]ModelOracle.Admission = undefined;
            _ = try ModelOracle.drain(&storage, .tool_continuation, &continued, 3);
            for (first, continued) |binding, admission| try std.testing.expectEqual(binding.turn_id, admission.permit.binding.turn_id);
        }
    }.run);
}

test "model admission oracle isolates a retry prefix, a changed offer and a first Turn" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var sessions: [2]Session = undefined;
            var first: [2]AttemptBinding = undefined;
            try ModelOracle.seed(&storage, &tmp, &sessions, &first);
            try storage.settleModelAttemptFailure(first[0], .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});
            var retry: protocol.SessionRetryCommand = .{ .retry_offer = first[0].turn_id };
            try retry.session.set(sessions[0].slice());
            try retry.key.set("retry");
            try std.testing.expect(storage.retrySession(&retry, .{}) == .accepted);
            try ModelOracle.submit(&storage, &tmp, sessions[0], "later", 0);
            try shared_fixtures.settleMessagesForTesting(&storage, &tmp, first[1], 1, false, null);
            var patch: wire_request.ConfigureCommand = .{};
            try patch.key.set("new-tools");
            patch.session = sessions[1];
            patch.configuration.tools = try .of(&.{ "bash", "web_search" });
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
            try ModelOracle.submit(&storage, &tmp, sessions[1], "changed", 1);
            const fresh = try configureTestSession(&storage, "fresh");
            try ModelOracle.submit(&storage, &tmp, fresh, "new", 2);
            var out: [3]ModelOracle.Admission = undefined;
            _ = try ModelOracle.drain(&storage, .message, &out, 3);
            for (out) |admission| {
                const session = &admission.watch.?.session;
                if (std.mem.eql(u8, session, sessions[0].slice())) {
                    try std.testing.expect(admission.permit.binding.turn_id != first[0].turn_id);
                    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE command_key='retry' AND turn_id=?1 AND retry_turn_id=?2", .{ admission.permit.binding.turn_id, first[0].turn_id }));
                } else if (std.mem.eql(u8, session, sessions[1].slice())) {
                    try std.testing.expectEqual(2, try store_testing.queryU64(&storage, "SELECT count(DISTINCT tool_set_id) FROM model_call WHERE session_ref=?1", .{sessions[1].slice()}));
                } else try std.testing.expectEqualStrings(fresh.slice(), session);
            }
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE command_key='later-0' AND turn_id IS NULL", .{}));
        }
    }.run);
}

test "model admission oracle defers pressure in one pass and prepares only the compound prefix" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var sessions: [4]Session = undefined;
            var first: [4]AttemptBinding = undefined;
            try ModelOracle.seed(&storage, &tmp, &sessions, &first);
            const text: [40]u8 = @splat('x');
            for (sessions, first, 0..) |session, binding, i| {
                var patch: wire_request.ConfigureCommand = .{};
                var buffer: [32]u8 = undefined;
                try patch.key.set(try std.fmt.bufPrint(&buffer, "policy-{d}", .{i}));
                patch.session = session;
                patch.configuration.compaction_trigger.state = .value;
                try patch.configuration.compaction_trigger.value.set(if (i == 3) "1" else "1000");
                patch.configuration.output_reservation.state = .value;
                try patch.configuration.output_reservation.value.set("0");
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                const key = try std.fmt.bufPrint(&buffer, "pressure-{d}", .{i});
                if (i == 1) {
                    try store_testing.submitTestMessageParts(&storage, &tmp, key, session.slice(), &.{
                        .{ .bytes = text[0..39] },
                        .{ .bytes = @embedFile("../../codecs/fixtures/image-input/pixel.png"), .kind = .{ .image = .{} } },
                    });
                } else try submitTestMessage(&storage, &tmp, key, key, session.slice(), text[0..if (i == 2) @as(usize, 40) else 39]);
                try DeferredAdmission.settleUsage(&storage, &tmp, binding);
            }
            if (!case.rerun) {
                var trial: ModelPlanTrial = .{ .storage = &storage };
                var contexts: [2]ModelPlanTrial.T.Context = undefined;
                const inputs = [_]ModelPlanTrial.T.Input{
                    ModelPlanTrial.input(&storage, sessions[0], 1, &contexts[0]),
                    ModelPlanTrial.input(&storage, sessions[1], 2, &contexts[1]),
                };
                var answers: [2]ModelPlanTrial.Plan.Answer = @splat(.{ .verdict = .gone });
                const selected = try trial.apply(&inputs, &answers);
                try std.testing.expectEqualSlices(usize, &.{2}, trial.widths[0..trial.attempts]);
                try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, selected.slice());
                try std.testing.expect(answers[1].verdict == .deferred and answers[1].verdict.deferred == .pressure);
                try ModelOracle.checkBinding(&storage, answers[0].verdict.committed);
                try std.testing.expectEqual(5, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
            }
            var out: [4]ModelOracle.Admission = undefined;
            const admitted = out[0..if (case.rerun) @as(usize, 4) else 3];
            const progress = try ModelOracle.drain(&storage, .message, admitted, 3);
            try std.testing.expect(progress.prepared);
            for (admitted) |admission| {
                const session = &admission.watch.?.session;
                const compact = std.mem.eql(u8, session, sessions[2].slice()) or std.mem.eql(u8, session, sessions[3].slice());
                try std.testing.expectEqual(if (compact) ModelOperationKind.compaction else ModelOperationKind.assistant_response, try storage.modelOperationKind(admission.permit.binding));
                try std.testing.expectEqual(@as(u64, @intFromBool(compact)), (try storage.inspectSessionForTesting(session)).pending_messages);
            }
        }
    }.run);
}

test "model admission oracle deepens a failed compaction beside a continuation and inherits its accepted floor" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "floor");
            const other = try configureTestSessionAsk(&storage, "peer");
            const first = try DeferredAdmission.failedCompaction(&storage, &tmp, session);
            try ModelOracle.submit(&storage, &tmp, other, "peer-input", 0);
            const peer = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, peer, "peer-output", &.{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
            var pair: [2]ModelOracle.Admission = undefined;
            _ = try ModelOracle.drain(&storage, .tool_continuation, &pair, 2);
            const deeper = if (pair[0].permit.binding.turn_id == first.turn_id) pair[0].permit.binding else pair[1].permit.binding;
            try std.testing.expectEqual(first.turn_id, deeper.turn_id);
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND history_level=1 AND history_dropped=1", .{deeper.operation_id}));
            const floor = try store_testing.queryU64(&storage, "SELECT history_floor FROM model_call WHERE operation_id=?1", .{deeper.operation_id});
            try settleCompactionForTesting(&storage, &tmp, deeper, &.{.compaction});
            var successor: [1]ModelOracle.Admission = undefined;
            _ = try ModelOracle.drain(&storage, .tool_continuation, &successor, 1);
            {
                var view: TestingPage = undefined;
                try shared_fixtures.openCheckedView(&storage, successor[0].permit.binding, &view);
                defer view.close();
                const coverage = try view.coverage();
                try std.testing.expectEqual(floor, coverage.floor.position);
                try std.testing.expect(!coverage.floor.own);
            }
            try shared_fixtures.settleMessagesForTesting(&storage, &tmp, successor[0].permit.binding, 1, false, null);
            var patch: wire_request.ConfigureCommand = .{};
            try patch.key.set("inherit-policy");
            patch.session = session;
            patch.configuration.compaction_trigger.state = .value;
            try patch.configuration.compaction_trigger.value.set("1");
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
            try ModelOracle.submit(&storage, &tmp, session, "again", 0);
            _ = try ModelOracle.drain(&storage, .message, &successor, 1);
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND purpose=1 AND history_floor=?2 AND history_level IS NULL", .{ successor[0].permit.binding.operation_id, floor }));
        }
    }.run);
}

test "retry admission takes the same due calls from the ready set and from the survey, oldest call first, skipping running ones" {
    try store_testing.forEachEngine(struct {
        fn run(store_case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |cold| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(store_case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const displaced = 2;
                const after_active = displaced + 1 + model_admission_domain.retry_admission_page_rows;
                const sessions = after_active + ready_set.max_due_picks;
                var operations: [sessions]u64 = undefined;
                for (&operations, 0..) |*operation, index| {
                    var key_buffer: [32]u8 = undefined;
                    const key = try std.fmt.bufPrint(&key_buffer, "retry-wide-{d}", .{index});
                    const session = try configureTestSession(&storage, key);
                    var message_buffer: [32]u8 = undefined;
                    const message = try std.fmt.bufPrint(&message_buffer, "retry-wide-message-{d}", .{index});
                    try submitTestMessage(&storage, &tmp, message, message, session.slice(), "r");
                    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    operation.* = binding.operation_id;
                    if (index == displaced) continue;
                    try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "retry-wide" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
                }
                const future = std.math.maxInt(i63);
                for (operations, 0..) |operation, index| {
                    const due: u64 = switch (index) {
                        0 => future - 1,
                        1 => future,
                        displaced => 0,
                        else => 1 + (sessions - index),
                    };
                    try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=?2,attempt_at=CASE WHEN ?2=0 THEN 1 END,retry_scheduled_at=CASE WHEN ?2>0 THEN 1 END WHERE operation_id=?1", .{ operation, due });
                }
                try store_testing.exec(&storage, "UPDATE model_call SET attempt_ordinal=?1 WHERE operation_id=?2", .{ retry_policy.maximum_attempts, operations[0] });
                storage.testingLane().ready.distrust();
                if (!cold) _ = try storage.dispatchWork(false, .fromFree(1, true));
                const Running = struct {
                    ids: [sessions]u64 = undefined,
                    len: usize = 0,
                    fn add(self: *@This(), id: u64) void {
                        self.ids[self.len] = id;
                        self.len += 1;
                    }
                    fn contains(context: *const anyopaque, id: u64) bool {
                        const self: *const @This() = @ptrCast(@alignCast(context));
                        return std.mem.indexOfScalar(u64, self.ids[0..self.len], id) != null;
                    }
                };
                var held: Running = .{};
                held.add(operations[1]);
                for (operations[displaced + 1 .. after_active]) |id| held.add(id);
                var running: ActiveOperationFilter = .{ .context = &held, .containsFn = Running.contains, .maximum_exclusions = held.len };
                var out: [ready_set.max_due_picks + 2]model_admission_domain.AttemptAdmission = undefined;
                var scheduled: ?u64 = null;
                try std.testing.expectEqual(!cold, storage.testingLane().current());
                const first = try storage.admitRetries(running, .{}, &scheduled, out[0..ready_set.max_due_picks]);
                try std.testing.expectEqual(@as(usize, ready_set.max_due_picks), first);
                try std.testing.expectEqual(@as(?u64, future), scheduled);
                for (out[0..first], 0..) |admission, i| {
                    const index = if (i == 0) displaced else after_active + i - 1;
                    try std.testing.expectEqual(operations[index], admission.permit.binding.operation_id);
                    try std.testing.expectEqual(@as(u64, 2), admission.permit.binding.attempt_ordinal);
                }
                for (out[0..first]) |admission| held.add(admission.permit.binding.operation_id);
                running.maximum_exclusions = held.len;
                if (cold) storage.testingLane().ready.distrust();
                const second = try storage.admitRetries(running, .{}, null, &out);
                try std.testing.expectEqual(@as(usize, 1), second);
                try std.testing.expectEqual(operations[sessions - 1], out[0].permit.binding.operation_id);
                held.add(out[0].permit.binding.operation_id);
                running.maximum_exclusions = held.len;
                if (cold) storage.testingLane().ready.distrust();
                scheduled = null;
                try std.testing.expectEqual(@as(usize, 0), try storage.admitRetries(running, .{}, &scheduled, &out));
                try std.testing.expectEqual(@as(?u64, future), scheduled);
            }
        }
    }.run);
}

fn retryRoutes(case: *store_testing.Case) !void {
    if (case.rerun) return;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    if (storage.lanes().len > 1) {
        var homed_chats: [2]change_ring.Id = undefined;
        const homed_admitted = try admitHomedChats(&storage, &tmp, "l1-retry", false, &homed_chats);
        for (homed_admitted) |admission| {
            try storage.settleModelAttemptFailure(admission.permit.binding, .{ .uncorrelated = "l1-retry" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
        }
        const homed_ops = [_]u64{ homed_admitted[0].permit.binding.operation_id, homed_admitted[1].permit.binding.operation_id };
        try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE resolution_code IS NULL", .{});
        for (storage.lanes()) |*lane| lane.ready.distrust();
        var retry_out: [2]model_admission_domain.AttemptAdmission = undefined;
        const Running = struct {
            ids: []const u64,
            fn contains(context: *const anyopaque, id: u64) bool {
                const self: *const @This() = @ptrCast(@alignCast(context));
                return std.mem.indexOfScalar(u64, self.ids, id) != null;
            }
        };
        const both: Running = .{ .ids = &homed_ops };
        try std.testing.expectEqual(@as(usize, 0), try storage.admitRetries(.{ .context = &both, .containsFn = Running.contains, .maximum_exclusions = homed_ops.len }, .{}, null, &retry_out));
        for (storage.lanes()) |*lane| lane.ready.distrust();
        const first_only: Running = .{ .ids = homed_ops[0..1] };
        try std.testing.expectEqual(@as(usize, 1), try storage.admitRetries(.{ .context = &first_only, .containsFn = Running.contains, .maximum_exclusions = 1 }, .{}, null, &retry_out));
        try std.testing.expectEqual(homed_ops[1], retry_out[0].permit.binding.operation_id);
        for (storage.lanes()) |*lane| lane.ready.distrust();
        const second_running: Running = .{ .ids = homed_ops[1..2] };
        try std.testing.expectEqual(@as(usize, 1), try storage.admitRetries(.{ .context = &second_running, .containsFn = Running.contains, .maximum_exclusions = 1 }, .{}, null, &retry_out));
        try std.testing.expectEqual(homed_ops[0], retry_out[0].permit.binding.operation_id);
        for (storage.lanes()) |*lane| lane.ready.distrust();
        try std.testing.expectEqual(@as(usize, 0), try storage.admitRetries(.{ .context = &both, .containsFn = Running.contains, .maximum_exclusions = homed_ops.len }, .{}, null, &retry_out));
        return;
    }
    var message: [32]u8 = undefined;
    var ids: [2]change_ring.Id = undefined;
    var operations: [2]u64 = undefined;
    for (0..2) |side| {
        const candidate = try store_testing.configureTestSessionHomedOn(&storage, @intCast(side), 2, if (side == 0) "route-a" else "route-b");
        ids[side] = candidate.slice()[0..change_ring.id_bytes].*;
        const text = try std.fmt.bufPrint(&message, "route-retry-{d}", .{side});
        try submitTestMessage(&storage, &tmp, text, text, candidate.slice(), "r");
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        operations[side] = binding.operation_id;
        try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "route-retry" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
    }
    try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE resolution_code IS NULL", .{});
    const lane = storage.testingLane();
    lane.ready.distrust();
    lane.count = 2;
    defer lane.count = 1;
    var out: [2]model_admission_domain.AttemptAdmission = undefined;
    var routed: [2]ready_set.DueRetry = undefined;
    const pass = try storage.admitRetryPassForTesting(ActiveOperationFilter.empty(), &out, &routed);
    try std.testing.expectEqual(@as(usize, 1), pass.admitted);
    try std.testing.expectEqual(operations[0], out[0].permit.binding.operation_id);
    try std.testing.expectEqual(@as(usize, 1), pass.routed);
    try std.testing.expectEqualSlices(u8, &ids[1], &routed[0].session);
    try std.testing.expect(!storage.isFenced());
    const Held = struct {
        id: u64,
        fn contains(context: *const anyopaque, id: u64) bool {
            const self: *const @This() = @ptrCast(@alignCast(context));
            return self.id == id;
        }
    };
    var held: Held = .{ .id = operations[0] };
    const running: ActiveOperationFilter = .{ .context = &held, .containsFn = Held.contains, .maximum_exclusions = 1 };
    lane.count = 1;
    lane.ready.distrust();
    try std.testing.expectEqual(@as(usize, 1), try storage.admitRetries(running, .{}, null, &out));
    try std.testing.expectEqual(operations[1], out[0].permit.binding.operation_id);
}

test "a cold retry survey writes this lane's due calls and hands the others to their home lane" {
    try store_testing.forEachEngine(retryRoutes);
}

test "L1 T01 retry routes take each home's due call once" {
    try store_testing.forEachEngine(retryRoutes);
}

test "model admission returns exactly the healthy sibling saved by the final run in either order" {
    try store_testing.forEachEngine(struct {
        const Damage = enum { detail, retry_detail, retry_ordinal, retry_negative, retry_position, retry_state };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Damage)) |damage| for (0..2) |bad| for ([_]usize{ 1, 2 }) |capacity| for ([_]bool{ false, true }) |cold| {
                const retry = damage != .detail;
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                if (damage != .detail and damage != .retry_detail and damage != .retry_state and storage.kind() == .mysql) continue;
                var peers: [2]Session = undefined;
                var first: [2]AttemptBinding = undefined;
                try ModelOracle.seed(&storage, &tmp, &peers, &first);
                for (first, 0..) |binding, i| {
                    if (retry) {
                        try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "retry" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
                    } else {
                        try shared_fixtures.settleMessagesForTesting(&storage, &tmp, binding, 1, false, null);
                        try ModelOracle.submit(&storage, &tmp, peers[i], "next", i);
                    }
                }
                if (retry) try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE resolution_code IS NULL", .{});
                storage.testingLane().ready.distrust();
                _ = try storage.dispatchWork(false, .fromFree(2, true));
                switch (damage) {
                    .detail, .retry_detail => try store_testing.handDelete(&storage, "UPDATE session_state SET detail='invalid' WHERE session_ref=?1", .{peers[bad].slice()}),
                    .retry_ordinal => try store_testing.handDelete(&storage, "UPDATE model_call SET attempt_ordinal=0 WHERE session_ref=?1 AND resolution_code IS NULL", .{peers[bad].slice()}),
                    .retry_negative => try store_testing.handDelete(&storage, "UPDATE model_call SET attempt_ordinal=-1 WHERE session_ref=?1 AND resolution_code IS NULL", .{peers[bad].slice()}),
                    .retry_position => try store_testing.handDelete(&storage, "UPDATE session_state SET next_position=0 WHERE session_ref=?1", .{peers[bad].slice()}),
                    .retry_state => try store_testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{peers[bad].slice()}),
                }
                storage.testingLane().hand_edits.left(store_testing.engineOf(storage.testingLane()).totalChanges());
                if (cold) storage.testingLane().ready.distrust();
                const mapped = try @import("../../os/pages.zig").Mapped(ModelOracle.Preparation).map();
                defer mapped.unmap();
                mapped.value.init();
                defer mapped.value.deinit();
                var out: [2]ModelOracle.Admission = undefined;
                var batch: Store.ModelAdmissions = .{ .out = out[0..capacity] };
                var view: TestingPage = undefined;
                view.page = .{ .binding = undefined, .active = false };
                var settings: HistoricalSettings = undefined;
                const start: historical_domain.RequestStart = .{ .view = view.pageFor(&storage), .settings = &settings };
                const result = if (retry) storage.admitRetryBatch(.empty(), .{}, null, &batch) else storage.admitModelBatch(.message, .{}, start, mapped.value, &batch);
                defer if (view.page.isActive()) view.close();
                var count = try result;
                if (count == 0) count = if (retry) try storage.admitRetryBatch(.empty(), .{}, null, &batch) else try storage.admitModelBatch(.message, .{}, start, mapped.value, &batch);
                const healthy = peers[1 - bad].slice();
                const ordinal = try store_testing.queryU64(&storage, "SELECT coalesce(max(attempt_ordinal),0) FROM model_call WHERE session_ref=?1 AND resolution_code IS NULL", .{healthy});
                try std.testing.expectEqual(if (retry) @as(u64, 2) else 1, ordinal);
                try std.testing.expectEqual(1, count);
                try std.testing.expect(!storage.isFenced());
                try std.testing.expectEqual(1, batch.items().len);
                try std.testing.expectEqual(batch.len == 1 and out[0].request_started, view.page.isActive());
                for (batch.items()) |answer| {
                    const binding = answer.permit.binding;
                    try std.testing.expectEqualStrings(healthy, &binding.session);
                    try std.testing.expectEqual(ordinal, binding.attempt_ordinal);
                    if (answer.request_started) try std.testing.expectEqualDeep(binding, view.page.binding);
                    if (retry) {
                        try std.testing.expectEqual(first[1 - bad].operation_id, binding.operation_id);
                    } else {
                        try ModelOracle.checkBinding(&storage, answer);
                        try std.testing.expect(answer.watch.?.generation <= storage.recordedGeneration() and answer.watch.?.staged != 0);
                    }
                }
            };
        }
    }.run);
}

test "a queued message whose captured skill is gone leaves only its chat out" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch {};
            const broken = try store_testing.configureTestSessionHomedOn(&storage, 0, 1, "lost-capture");
            const healthy = try store_testing.configureTestSessionHomedOn(&storage, 0, 1, "kept-capture");
            try store_testing.submitTestMessageBound(&storage, &tmp, "lost", "lost", broken.slice(), "next", .{ .skills = &.{.{ .name = "skill-a", .bytes = "a skill" }} });
            try submitTestMessage(&storage, &tmp, "kept", "kept", healthy.slice(), "next");
            try store_testing.handDelete(&storage, "DELETE FROM context_capture WHERE session_ref=?1", .{broken.slice()});
            const admitted = (try storage.admitNextModelAttempt(.{})).?;
            try std.testing.expectEqualStrings(healthy.slice(), &admitted.permit.binding.session);
            try std.testing.expect(try storage.admitNextModelAttempt(.{}) == null);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "store.mysql a damaged retry leaves the healthy one on either connection" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    for (0..2) |bad| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch {};
        var peers: [2]change_ring.Id = undefined;
        var operations: [2]u64 = undefined;
        const chats = [2]Session{ try configurePendingSession(&storage, &tmp, 0, "retry-lane-a"), try configurePendingSession(&storage, &tmp, 1, "retry-lane-b") };
        for (0..2) |_| {
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const side: usize = if (std.mem.eql(u8, &binding.session, chats[0].slice())) 0 else 1;
            peers[side] = binding.session[0..change_ring.id_bytes].*;
            operations[side] = binding.operation_id;
            try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "retry" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
        }
        try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE resolution_code IS NULL", .{});
        try store_testing.handDelete(&storage, "UPDATE session_state SET detail='invalid' WHERE session_ref=?1", .{chats[bad].slice()});
        for (storage.lanes()) |*lane| {
            lane.hand_edits.left(store_testing.engineOf(lane).totalChanges());
            lane.ready.distrust();
        }
        var out: [2]model_admission_domain.AttemptAdmission = undefined;
        try std.testing.expectEqual(@as(usize, 1), try storage.admitRetries(ActiveOperationFilter.empty(), .{}, null, &out));
        try std.testing.expectEqual(operations[1 - bad], out[0].permit.binding.operation_id);
        try std.testing.expect(!storage.isFenced());
    }
}

test "damaged rows drop only their chat from admission on every path" {
    try store_testing.forEachEngine(struct {
        const Missing = enum { session_revision, session_state, model_call, admission, conversation_entry, content, context_capture };
        const Path = enum { warm, one, cold, unit };
        const Bad = enum { first, middle, only };

        fn run(case: *store_testing.Case) !void {
            var wrong: usize = 0;
            for (std.enums.values(Missing)) |missing| for (std.enums.values(Bad)) |bad| for (std.enums.values(Path)) |path| {
                check(case, missing, bad, path) catch |err| {
                    std.debug.print("missing {t} from the {t} member on {t}: {t}\n", .{ missing, bad, path, err });
                    wrong += 1;
                };
            };
            try std.testing.expectEqual(0, wrong);
        }

        fn check(case: *store_testing.Case, missing: Missing, bad: Bad, path: Path) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch {};
            var all: [3]Session = undefined;
            var first: [3]AttemptBinding = undefined;
            const peers = all[0..if (bad == .only) 1 else 3];
            try ModelOracle.seed(&storage, &tmp, peers, first[0..peers.len]);
            const broken: usize = if (bad == .middle) 1 else 0;
            for (first[0..peers.len], 0..) |binding, i| {
                try shared_fixtures.settleMessagesForTesting(&storage, &tmp, binding, 1, false, null);
                if (missing == .context_capture and i == broken) {
                    try store_testing.submitTestMessageBound(&storage, &tmp, "skilled", "skilled", peers[i].slice(), "next", .{ .skills = &.{.{ .name = "skill-a", .bytes = "a skill" }} });
                } else try ModelOracle.submit(&storage, &tmp, peers[i], "next", i);
            }
            _ = try storage.dispatchWork(false, .fromFree(peers.len, true));
            const session = peers[broken].slice();
            switch (missing) {
                .content => try store_testing.handDelete(&storage, "DELETE FROM content WHERE content_id IN (SELECT content_id FROM admission WHERE session_ref=?1 AND turn_id IS NULL)", .{session}),
                inline else => |table| try store_testing.handDelete(&storage, "DELETE FROM " ++ @tagName(table) ++ " WHERE session_ref=?1", .{session}),
            }
            for (storage.lanes()) |*lane| lane.hand_edits.left(store_testing.engineOf(lane).totalChanges());
            const mapped = try @import("../../os/pages.zig").Mapped(ModelOracle.Preparation).map();
            defer mapped.unmap();
            mapped.value.init();
            defer mapped.value.deinit();
            var out: [3]ModelOracle.Admission = undefined;
            var admitted: usize = 0;
            var bad_admitted: usize = 0;
            for (0..2 * all.len) |_| {
                for (storage.lanes()) |*lane| {
                    if (path == .cold) lane.ready.distrust();
                    var batch: Store.ModelAdmissions = .{ .out = out[0..1] };
                    const count = switch (path) {
                        .warm => try storage.admitModels(.message, .{}, null, mapped.value, &out),
                        .one, .cold => try storage.admitModels(.message, .{}, null, mapped.value, out[0..1]),
                        .unit => try admitUnit(lane, .message, .{}, mapped.value, &batch),
                    };
                    lane.hand_edits.left(store_testing.engineOf(lane).totalChanges());
                    for (out[0..count]) |answer| {
                        if (std.mem.eql(u8, &answer.session, session)) bad_admitted += 1 else admitted += 1;
                    }
                }
            }
            try std.testing.expect(!storage.isFenced());
            if (missing == .session_state or missing == .admission) for (storage.lanes()) |*lane| lane.ready.distrust();
            try std.testing.expect(!(try storage.dispatchWork(false, .fromFree(peers.len, true))).message);
            try std.testing.expectEqual(0, bad_admitted);
            try std.testing.expectEqual(peers.len - 1, admitted);
            try std.testing.expectEqual(0, try storage.admitModels(.message, .{}, null, mapped.value, &out));
            try std.testing.expect(!storage.isFenced());
            if (peers.len > 1) try ModelOracle.submit(&storage, &tmp, peers[2], "after", 0);
        }
    }.run);
}

test "a chat whose stored reference is not a Session ID holds up no other chat's message" {
    try store_testing.forEachEngine(struct {
        const unspellable = "a chat"[0..@sizeOf(change_ring.Id)];

        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |through_unit| try check(case, through_unit);
        }

        fn check(case: *store_testing.Case, through_unit: bool) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch {};
            if (store_testing.refusesDamage(&storage, "UPDATE session SET session_ref='" ++ unspellable)) return;
            const damaged = try configureTestSession(&storage, "damaged");
            try ModelOracle.submit(&storage, &tmp, damaged, "damaged-input", 0);
            const healthy = try configureTestSession(&storage, "healthy");
            try ModelOracle.submit(&storage, &tmp, healthy, "healthy-input", 0);
            inline for (.{ "session", "session_state", "session_revision", "admission", "conversation_entry" }) |table| {
                try store_testing.handDelete(&storage, "UPDATE " ++ table ++ " SET session_ref='" ++ unspellable ++ "' WHERE session_ref=?1", .{damaged.slice()});
            }
            session_facts.HeadOracle.damaged = unspellable.*;
            defer session_facts.HeadOracle.damaged = null;
            const mapped = try @import("../../os/pages.zig").Mapped(ModelOracle.Preparation).map();
            defer mapped.unmap();
            mapped.value.init();
            defer mapped.value.deinit();
            var out: [1]ModelOracle.Admission = undefined;
            var admitted: usize = 0;
            for (storage.lanes()) |*lane| {
                lane.hand_edits.left(store_testing.engineOf(lane).totalChanges());
                lane.ready.distrust();
            }
            for (0..4) |_| {
                if (!through_unit) {
                    admitted += try storage.admitModels(.message, .{}, null, mapped.value, &out);
                    continue;
                }
                for (storage.lanes()) |*lane| {
                    var batch: Store.ModelAdmissions = .{ .out = &out };
                    admitted += try admitUnit(lane, .message, .{}, mapped.value, &batch);
                }
            }
            try std.testing.expectEqual(1, admitted);
            try std.testing.expectEqualStrings(healthy.slice(), &out[0].session);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a Turn never continues for a queued message whose row is gone or taken" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            inline for (.{ "UPDATE admission SET turn_id=999999937", "DELETE FROM admission" }) |damage| try check(case, damage);
        }

        fn check(case: *store_testing.Case, comptime damage: []const u8) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch {};
            var sessions: [2]Session = undefined;
            var bindings: [2]AttemptBinding = undefined;
            try ModelOracle.seed(&storage, &tmp, &sessions, &bindings);
            for (sessions, bindings, 0..) |session, binding, i| {
                try ModelOracle.submit(&storage, &tmp, session, "queued", i);
                try shared_fixtures.settleMessagesForTesting(&storage, &tmp, binding, 1, false, null);
            }
            const mapped = try @import("../../os/pages.zig").Mapped(ModelOracle.Preparation).map();
            defer mapped.unmap();
            mapped.value.init();
            defer mapped.value.deinit();
            session_facts.HeadOracle.damaged = sessions[0].slice()[0..@sizeOf(change_ring.Id)].*;
            defer session_facts.HeadOracle.damaged = null;
            try store_testing.handDelete(&storage, damage ++ " WHERE session_ref=?1 AND turn_id IS NULL", .{sessions[0].slice()});
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE turn_id IS NULL", .{}));
            for (storage.lanes()) |*lane| lane.hand_edits.left(store_testing.engineOf(lane).totalChanges());
            var out: [2]ModelOracle.Admission = undefined;
            var admitted: usize = 0;
            for (0..4) |_| for ([_]model_admission_domain.ModelAdmissionKind{ .message, .open_turn_message, .tool_continuation }) |kind| for (out[0..try storage.admitModels(kind, .{}, null, mapped.value, &out)]) |answer| {
                try std.testing.expectEqualStrings(sessions[1].slice(), &answer.session);
                admitted += 1;
            };
            try std.testing.expectEqual(1, admitted);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a connection leaves out damaged chats instead of picking them forever, and still starts a healthy one" {
    try store_testing.forEachEngine(struct {
        const Chat = enum { lost_continuation, numberless_turn, lost_open_turn, lost_answered_turn, huge_history, reused_position, last_position, endless_pending, zero_context, last_version };

        fn run(case: *store_testing.Case) !void {
            for ([_][]const Chat{ &.{.lost_open_turn}, &.{.lost_answered_turn}, &.{.last_position}, &.{.numberless_turn}, &.{.endless_pending}, &.{.zero_context}, &.{.huge_history}, &.{.last_version}, &.{.reused_position}, &.{ .lost_continuation, .lost_open_turn }, std.enums.values(Chat) }) |chats| try check(case, chats);
        }

        const Opened = struct { session: Session, binding: ?AttemptBinding };

        fn open(storage: *Store, tmp: *std.testing.TmpDir, chat: Chat) !Opened {
            const name = @tagName(chat);
            const session = if (chat == .huge_history) try configureCompacting(storage, name) else try configureTestSessionAsk(storage, name);
            if (chat == .last_position or chat == .last_version or chat == .zero_context or chat == .endless_pending) return .{ .session = session, .binding = null };
            try ModelOracle.submit(storage, tmp, session, "first", @backingInt(chat));
            const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try std.testing.expectEqualStrings(session.slice(), &binding.session);
            return .{ .session = session, .binding = binding };
        }

        fn prepare(storage: *Store, tmp: *std.testing.TmpDir, chat: Chat, opened: Opened) !void {
            const name = @tagName(chat);
            const session = opened.session;
            const binding = opened.binding orelse return ModelOracle.submit(storage, tmp, session, "first", @backingInt(chat));
            if (chat == .reused_position) {
                try shared_fixtures.settleMessagesForTesting(storage, tmp, binding, 1, false, null);
                return ModelOracle.submit(storage, tmp, session, "queued", @backingInt(chat));
            }
            if (chat == .lost_answered_turn or chat == .huge_history) {
                try ModelOracle.submit(storage, tmp, session, "queued", @backingInt(chat));
                return shared_fixtures.settleMessagesForTesting(storage, tmp, binding, 1, false, null);
            }
            try settleCallsForTesting(storage, tmp, binding, name, &.{.{ .item_id = "item", .name = if (chat == .lost_open_turn) "bash" else "absent", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{\\\"cmd\\\":\\\"true\\\"}", .decoded_arguments = "{\"cmd\":\"true\"}" }});
            if (chat == .lost_open_turn) try ModelOracle.submit(storage, tmp, session, "queued", @backingInt(chat));
        }

        fn configureCompacting(storage: *Store, name: []const u8) !Session {
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var configure = try completeConfiguration(name, "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            configure.configuration.compaction_trigger.state = .value;
            try configure.configuration.compaction_trigger.value.set("100000");
            return (try storage.configure(&configure, .{})).accepted.session;
        }

        fn damage(storage: *Store, session: Session, chat: Chat) !void {
            switch (chat) {
                .lost_open_turn, .lost_answered_turn => try store_testing.handDelete(storage, "DELETE FROM turn WHERE session_ref=?1", .{session.slice()}),
                .last_version => try store_testing.handDelete(storage, "UPDATE session_state SET state_version=9223372036854775807 WHERE session_ref=?1", .{session.slice()}),
                .reused_position => try store_testing.handDelete(storage, "UPDATE session_state SET next_position=?2 WHERE session_ref=?1", .{ session.slice(), try store_testing.queryU64(storage, "SELECT min(session_position) FROM conversation_entry WHERE session_ref=?1", .{session.slice()}) }),
                .zero_context => try store_testing.handDelete(storage, "UPDATE session_state SET context=?2 WHERE session_ref=?1", .{ session.slice(), "{\"base\":{\"position\":0,\"floor\":0,\"provider\":\"openai\",\"codec\":\"openai-responses/2\",\"model\":\"model-a\",\"host\":0}}" }),
                .huge_history => try store_testing.handDelete(storage, "UPDATE session_state SET history_entry_bytes=9223372036854775807,history_item_bytes=9223372036854775807 WHERE session_ref=?1", .{session.slice()}),
                .last_position => try store_testing.handDelete(storage, "UPDATE session_state SET next_position=9223372036854775807 WHERE session_ref=?1", .{session.slice()}),
                .lost_continuation, .numberless_turn, .endless_pending => {
                    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                    defer arena.deinit();
                    const detail = @import("../../session_state.zig").detail;
                    var state = detail.decode((try store_testing.headForTesting(storage, arena.allocator(), session.slice())).?).?;
                    switch (chat) {
                        .numberless_turn => state.turn.?.first_admission = 0,
                        .endless_pending => state.pending = .{ .instructions = 1, .instructions_bytes = std.math.maxInt(i64), .agents_md = 1, .agents_md_bytes = std.math.maxInt(i64) },
                        .lost_continuation => {
                            state.turn.?.facts.continues = false;
                            state.turn.?.facts.current.?.unanswered = 1;
                        },
                        else => unreachable,
                    }
                    try store_testing.writeHeadForTesting(storage, session.slice(), detail.encode(state).slice());
                },
            }
        }

        fn check(case: *store_testing.Case, chats: []const Chat) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch {};
            var sessions: [std.enums.values(Chat).len]Session = undefined;
            var opened: [sessions.len]Opened = undefined;
            for (chats, opened[0..chats.len], sessions[0..chats.len]) |chat, *turn, *session| {
                turn.* = try open(&storage, &tmp, chat);
                session.* = turn.session;
            }
            for (chats, opened[0..chats.len]) |chat, turn| try prepare(&storage, &tmp, chat, turn);
            const healthy = try configureTestSession(&storage, "healthy");
            try ModelOracle.submit(&storage, &tmp, healthy, "healthy-input", 9);
            _ = try storage.dispatchWork(false, .fromFree(2, true));
            storage.testing_oracles = false;
            for (chats, sessions[0..chats.len]) |chat, session| try damage(&storage, session, chat);
            const mapped = try @import("../../os/pages.zig").Mapped(ModelOracle.Preparation).map();
            defer mapped.unmap();
            mapped.value.init();
            defer mapped.value.deinit();
            var admitted: usize = 0;
            for (storage.lanes()) |*lane| {
                lane.hand_edits.left(store_testing.engineOf(lane).totalChanges());
                lane.ready.distrust();
                var wake = try @import("../../DispatchWake.zig").init();
                defer wake.deinit();
                var unit: @import("../lane_unit.zig").Unit = .{ .lane = lane };
                unit.attach(wake.sender());
                defer {
                    unit.stop();
                    unit.detach();
                }
                var kind: model_admission_domain.ModelAdmissionKind = .message;
                for (0..32) |_| {
                    if (!lane.current()) {
                        _ = try unit.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(1, true) } });
                        while (!unit.advance()) unit.awaitForTesting();
                        try unit.completion().survey;
                    }
                    const found = lane.ready.answers(lane.admissionGate(), false, .fromFree(1, true));
                    if (found.message == null and found.continuation == null) break;
                    if (found.message != null and found.continuation != null) {
                        kind = if (kind == .message) .tool_continuation else .message;
                    } else kind = if (found.message == null) .tool_continuation else .message;
                    try std.testing.expect(try unit.admit(kind, mapped.value, 1, null, .{}));
                    while (!unit.advance()) unit.awaitForTesting();
                    const completed = unit.completion().admission;
                    _ = try completed.result;
                    for (completed.saved) |answer| {
                        try std.testing.expectEqualStrings(healthy.slice(), &answer.session);
                        lane.finishAttempt(.of(answer.permit.binding), null);
                        admitted += 1;
                    }
                } else return error.DispatchNeverSettled;
            }
            try std.testing.expectEqual(1, admitted);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "model admission sets aside the Session whose history floor cannot be chosen and admits its peer" {
    try store_testing.forEachEngine(struct {
        const Missing = enum { conversation_entry, content, model_call };
        const When = enum { before_the_pick, under_a_deferred_read };

        fn run(case: *store_testing.Case) !void {
            var wrong: usize = 0;
            for (std.enums.values(Missing)) |missing| for (std.enums.values(When)) |when| {
                check(case, missing, when) catch |err| {
                    std.debug.print("missing {t} {t} of a history floor: {t}\n", .{ missing, when, err });
                    wrong += 1;
                };
            };
            try std.testing.expectEqual(0, wrong);
        }

        fn check(case: *store_testing.Case, missing: Missing, when: When) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch {};
            const session = try configureTestSession(&storage, "floor");
            const other = try configureTestSessionAsk(&storage, "peer");
            _ = try DeferredAdmission.failedCompaction(&storage, &tmp, session);
            try ModelOracle.submit(&storage, &tmp, other, "peer-input", 0);
            const peer = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, peer, "peer-output", &.{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
            const mapped = try @import("../../os/pages.zig").Mapped(ModelOracle.Preparation).map();
            defer mapped.unmap();
            mapped.value.init();
            defer mapped.value.deinit();
            var out: [2]ModelOracle.Admission = undefined;
            var admitted: usize = 0;
            if (when == .under_a_deferred_read) {
                var batch: Store.ModelAdmissions = .{ .out = &out };
                try std.testing.expectEqual(0, try admitUnit(storage.testingLane(), .tool_continuation, .{}, mapped.value, &batch));
                try std.testing.expect(mapped.value.pending());
            }
            switch (missing) {
                .conversation_entry => try store_testing.handDelete(&storage, "DELETE FROM conversation_entry WHERE session_ref=?1", .{session.slice()}),
                .content => try store_testing.handDelete(&storage, "DELETE FROM content WHERE content_id IN (SELECT content_id FROM conversation_entry WHERE session_ref=?1)", .{session.slice()}),
                .model_call => try store_testing.handDelete(&storage, "DELETE FROM model_call WHERE session_ref=?1", .{session.slice()}),
            }
            storage.testingLane().hand_edits.left(store_testing.engineOf(storage.testingLane()).totalChanges());
            for (0..8) |_| for (out[0..try storage.admitModels(.tool_continuation, .{}, null, mapped.value, &out)]) |answer| {
                try std.testing.expect(!std.mem.eql(u8, &answer.session, session.slice()));
                admitted += 1;
            };
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(1, admitted);
        }
    }.run);
}

const LaneState = enum { cold, warm, distrusted, stale };

pub fn admitUnit(lane: *store_core.Lane, kind: @import("../domain/model_admission.zig").ModelAdmissionKind, faults: Faults, preparation: *model_admission_domain.AdmissionPreparation, batch: *Store.ModelAdmissions) !usize {
    var unit: @import("../lane_unit.zig").Unit = .{ .lane = lane };
    var wake = try @import("../../DispatchWake.zig").init();
    defer wake.deinit();
    const attached = lane.host.lanes().len > 1;
    if (attached) unit.attach(wake.sender());
    defer if (attached) {
        unit.stop();
        unit.detach();
    } else {
        lane.inbox.protected.deinit(std.heap.page_allocator);
        lane.inbox.protected = .empty;
    };
    const current = lane.current();
    if (!current) {
        _ = try unit.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(batch.out.len, true) } });
        while (!unit.advance()) unit.awaitForTesting();
        try unit.completion().survey;
    }
    try std.testing.expect(try unit.admit(kind, preparation, if (current) batch.out.len else 1, null, faults));
    while (!unit.advance()) unit.awaitForTesting();
    const completed = unit.completion().admission;
    if (unit.lost()) try std.testing.expect(lane.host.isFenced() and completed.saved.len == 0);
    for (completed.saved) |saved| batch.add(saved);
    return completed.result;
}

fn admitOnce(storage: *Store, use_unit: bool, faults: Faults, preparation: *model_admission_domain.AdmissionPreparation, batch: *Store.ModelAdmissions) !usize {
    if (use_unit) return admitUnit(storage.testingLane(), .message, faults, preparation, batch);
    return storage.admitModelBatch(.message, faults, null, preparation, batch);
}

fn loseWarmAdmission(lane: *store_core.Lane, preparation: *model_admission_domain.AdmissionPreparation, width: usize, attempts: *usize) !void {
    attempts.* += 1;
    if (attempts.* > 1) return;
    const T = model_admission_domain.AdmitModel;
    var picks: [Store.AdmissionUnit.limit]ready_set.Pick = undefined;
    var contexts: [Store.AdmissionUnit.limit]T.Context = undefined;
    var inputs: [Store.AdmissionUnit.limit]T.Input = undefined;
    var answers: [Store.AdmissionUnit.limit]T.Group.Answer = undefined;
    const cohort = T.Input.cohort(lane, .message, null, preparation, null, picks[0..width], &inputs, &contexts);
    try std.testing.expectEqual(width, cohort.len);
    _ = try @import("../transition.zig").applyGroup(lane, T, cohort, &answers, T.Input.options(cohort, .{}));
}

fn admitFixture(case: *store_testing.Case, count: usize, comptime use_unit: bool, comptime state: LaneState, faults: Faults, ids: []change_ring.Id, out: []model_admission_domain.AttemptAdmission) !usize {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var first_session: Session = undefined;
    for (0..count) |index| {
        var key_buffer: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buffer, "unit-{d}", .{index});
        var message_buffer: [32]u8 = undefined;
        const message = try std.fmt.bufPrint(&message_buffer, "unit-message-{d}", .{index});
        const session = try configureTestSession(&storage, key);
        if (index == 0) first_session = session;
        ids[index] = session.slice()[0..change_ring.id_bytes].*;
        try submitTestMessage(&storage, &tmp, message, message, session.slice(), "q");
    }
    if (state != .cold) {
        _ = try storage.dispatchWork(false, .fromFree(count, true));
        try std.testing.expect(storage.testingLane().current());
    }
    if (state == .distrusted) storage.testingLane().ready.distrust();
    if (state == .stale) {
        try store_testing.handDelete(&storage, "DELETE FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{first_session.slice()});
        storage.testingLane().hand_edits.left(store_testing.engineOf(storage.testingLane()).totalChanges());
    }
    const mapped = try @import("../../os/pages.zig").Mapped(model_admission_domain.AdmissionPreparation).map();
    defer mapped.unmap();
    mapped.value.init();
    defer mapped.value.deinit();
    var batch: Store.ModelAdmissions = .{ .out = if (use_unit) out[0..count] else out };
    if (faults.attempt_before_commit) {
        try std.testing.expectError(error.InjectedAttemptCommitFailure, admitOnce(&storage, use_unit, faults, mapped.value, &batch));
        try std.testing.expectEqual(@as(usize, 0), batch.items().len);
        try std.testing.expect(storage.isFenced());
        try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
        return 0;
    }
    const replay = case.rerun and state == .warm;
    const before = if (replay) store_testing.mysqlReconnects(&storage) else 0;
    if (replay and use_unit) {
        var attempts: usize = 0;
        try storage.queue().write(loseWarmAdmission, storage.testingLane(), .{ mapped.value, count, &attempts });
        try std.testing.expectEqual(@as(usize, 2), attempts);
        try std.testing.expect(!storage.testingLane().current());
        try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
    }
    const admitted = try admitOnce(&storage, use_unit, .{ .admission_timing = faults.admission_timing }, mapped.value, &batch);
    try std.testing.expectEqual(admitted, batch.items().len);
    if (replay) {
        try std.testing.expect(store_testing.mysqlReconnects(&storage) > before);
        try std.testing.expectEqual(@as(usize, 1), admitted);
    }
    try std.testing.expectEqual(admitted, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
    for (batch.items()) |admission| {
        try ModelOracle.checkBinding(&storage, admission);
        try std.testing.expect(admission.watch.?.staged != 0);
    }
    if (state == .stale) {
        const width = @import("../transition.zig").cohort_max;
        var picks: [width]ready_set.Pick = undefined;
        try std.testing.expect(case.rerun or storage.testingLane().ready.trusted());
        if (storage.testingLane().ready.trusted()) for (storage.testingLane().ready.oldestModels(.of(storage.servedSet(), storage.connectionPauses()), .message, &picks)) |pick| {
            try std.testing.expect(!std.mem.eql(u8, &pick.session, &ids[0]));
        };
    }
    if (faults.admission_timing) |timing| {
        try std.testing.expect(timing.requested_ns != 0);
        try std.testing.expect(timing.acquired_ns != 0);
        try std.testing.expect(timing.requested_ns <= timing.acquired_ns);
        try std.testing.expect(timing.acquired_ns <= timing.released_ns);
    }
    return admitted;
}

const TwoLane = struct {
    first: Session,
    second: Session,
    ids: [2]change_ring.Id,
};

fn configurePendingSession(storage: *Store, tmp: *std.testing.TmpDir, home: u8, comptime name: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    const session = try store_testing.configureTestSessionHomedOn(storage, home, store_core.compiled_lanes, name);
    try submitTestMessage(storage, tmp, name ++ "-message", name ++ "-message", session.slice(), "q");
    return session;
}

fn openTwoLaneSessions(storage: *Store, tmp: *std.testing.TmpDir) !TwoLane {
    try store_testing.openMysql(storage, tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    const first = try configurePendingSession(storage, tmp, 0, "unit-lane-a");
    const second = try configurePendingSession(storage, tmp, 1, "unit-lane-b");
    _ = try storage.dispatchWork(false, .fromFree(2, true));
    try std.testing.expect(storage.bindTo(&first.slice()[0..change_ring.id_bytes].*).current());
    try std.testing.expect(storage.bindTo(&second.slice()[0..change_ring.id_bytes].*).current());
    return .{ .first = first, .second = second, .ids = .{ first.slice()[0..change_ring.id_bytes].*, second.slice()[0..change_ring.id_bytes].* } };
}

fn configuredIndex(ids: []const change_ring.Id, session: change_ring.Id) !usize {
    for (ids, 0..) |id, index| {
        if (std.mem.eql(u8, &id, &session)) return index;
    }
    return error.TestUnexpectedResult;
}

fn expectUnitMatchesBatch(case: *store_testing.Case, count: usize, comptime state: LaneState, faults: Faults) !usize {
    const width = @import("../transition.zig").cohort_max;
    var single_ids: [width]change_ring.Id = undefined;
    var unit_ids: [width]change_ring.Id = undefined;
    var single_out: [width]model_admission_domain.AttemptAdmission = undefined;
    var unit_out: [width]model_admission_domain.AttemptAdmission = undefined;
    const single = try admitFixture(case, count, false, state, faults, &single_ids, &single_out);
    const independent = try admitFixture(case, count, true, state, faults, &unit_ids, &unit_out);
    try std.testing.expectEqual(single, independent);
    for (single_out[0..single], unit_out[0..independent]) |expected, actual| {
        try std.testing.expectEqual(try configuredIndex(single_ids[0..count], expected.session), try configuredIndex(unit_ids[0..count], actual.session));
        try std.testing.expectEqual(expected.permit.binding.operation_id, actual.permit.binding.operation_id);
    }
    return single;
}

test "a warm one-lane unit admission matches the single-lane batch admission" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const width = @import("../transition.zig").cohort_max;
            for ([_]usize{ 1, 2, Store.AdmissionUnit.limit }) |count| {
                const admitted = try expectUnitMatchesBatch(case, count, .warm, .{});
                try std.testing.expect(admitted >= 1 and admitted <= count);
            }
            if (width > Store.AdmissionUnit.limit) {
                var ids: [width]change_ring.Id = undefined;
                var out: [width]model_admission_domain.AttemptAdmission = undefined;
                const admitted = try admitFixture(case, width, false, .warm, .{}, &ids, &out);
                try std.testing.expect(admitted >= 1 and admitted <= width);
            }
        }
    }.run);
}

test "a distrusted one-lane unit admission matches the single-lane batch admission" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]usize{ 1, 2 }) |count| {
                try std.testing.expectEqual(@as(usize, 1), try expectUnitMatchesBatch(case, count, .distrusted, .{}));
            }
        }
    }.run);
}

test "a stale ready member is refreshed the same by the unit and the single-lane admission" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try std.testing.expectEqual(@as(usize, 0), try expectUnitMatchesBatch(case, 1, .stale, .{}));
            try std.testing.expectEqual(@as(usize, 1), try expectUnitMatchesBatch(case, 2, .stale, .{}));
        }
    }.run);
}

test "an attempt commit failure admits nothing on either caller" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]usize{ 1, 2 }) |count| {
                _ = try expectUnitMatchesBatch(case, count, .warm, .{ .attempt_before_commit = true });
            }
        }
    }.run);
}

test "admission timing stamps are ordered for the unit and the single-lane caller" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const width = @import("../transition.zig").cohort_max;
            var ids: [width]change_ring.Id = undefined;
            var out: [width]model_admission_domain.AttemptAdmission = undefined;
            inline for ([_]bool{ false, true }) |use_unit| {
                var timing: Faults.AdmissionTiming = .{ .requested_ns = 0, .acquired_ns = 0, .released_ns = 0 };
                _ = try admitFixture(case, 2, use_unit, .warm, .{ .admission_timing = &timing }, &ids, &out);
                try std.testing.expect(timing.requested_ns <= timing.acquired_ns);
                try std.testing.expect(timing.acquired_ns <= timing.released_ns);
            }
        }
    }.run);
}

fn expectOnePerLane(ids: []const change_ring.Id, admissions: []const model_admission_domain.AttemptAdmission) !void {
    var seen = [_]bool{ false, false };
    for (admissions) |admission| {
        const index = try configuredIndex(ids, admission.session);
        try std.testing.expect(!seen[index]);
        seen[index] = true;
    }
    try std.testing.expect(seen[0] and seen[1]);
}

fn admitTwoLanes(storage: *Store, batch: *Store.ModelAdmissions) !usize {
    const mapped = try @import("../../os/pages.zig").Mapped(model_admission_domain.AdmissionPreparation).map();
    defer mapped.unmap();
    mapped.value.init();
    defer mapped.value.deinit();
    for (storage.lanes()[0..2]) |*lane| {
        var one: Store.ModelAdmissions = .{ .out = batch.out[batch.len..][0..1] };
        batch.len += try admitUnit(lane, .message, .{}, mapped.value, &one);
    }
    return batch.len;
}

test "store.mysql unit admission saves one attempt per lane" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    const two = try openTwoLaneSessions(&storage, &tmp);
    defer storage.close() catch unreachable;
    var out: [2]model_admission_domain.AttemptAdmission = undefined;
    var batch: Store.ModelAdmissions = .{ .out = &out };
    try std.testing.expectEqual(@as(usize, 2), try admitTwoLanes(&storage, &batch));
    try std.testing.expectEqual(@as(usize, 2), batch.items().len);
    try expectOnePerLane(&two.ids, batch.items());
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
    try std.testing.expect(!storage.isFenced());
}

test "store.mysql unit admission reselects only the failed lane on loss before COMMIT" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    const two = try openTwoLaneSessions(&storage, &tmp);
    defer storage.close() catch {};
    const state_a = store_testing.engineOf(storage.bindTo(&two.ids[0])).mysql.state;
    const state_b = store_testing.engineOf(storage.bindTo(&two.ids[1])).mysql.state;
    const before_a = state_a.testing_shape.reconnects;
    const before_b = state_b.testing_shape.reconnects;
    state_b.testing_drop = .before_commit;
    var out: [2]model_admission_domain.AttemptAdmission = undefined;
    var batch: Store.ModelAdmissions = .{ .out = &out };
    try std.testing.expectEqual(1, try admitTwoLanes(&storage, &batch));
    try std.testing.expectEqual(@as(usize, 1), batch.items().len);
    try std.testing.expectEqualDeep(two.ids[0], batch.items()[0].session);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
    try std.testing.expectEqual(before_b + 1, state_b.testing_shape.reconnects);
    try std.testing.expectEqual(before_a, state_a.testing_shape.reconnects);
    try std.testing.expect(!storage.isFenced() and !storage.redoPending());
    var preparation: model_admission_domain.AdmissionPreparation = .{};
    defer preparation.deinit();
    var retry: Store.ModelAdmissions = .{ .out = out[1..] };
    try std.testing.expectEqual(1, try admitUnit(storage.bindTo(&two.ids[1]), .message, .{}, &preparation, &retry));
    try std.testing.expectEqualDeep(two.ids[1], retry.items()[0].session);
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
}

test "store.mysql unit admission keeps the other lane when a lane is refused entry" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    const two = try openTwoLaneSessions(&storage, &tmp);
    defer storage.close() catch unreachable;
    var out: [2]model_admission_domain.AttemptAdmission = undefined;
    var batch: Store.ModelAdmissions = .{ .out = &out };
    const deferral = storage.queue().groupForTesting();
    defer deferral.end();
    const lane_b = storage.bindTo(&two.ids[1]);
    storage.launchGate().block(storage.io, lane_b.index);
    const result = admitTwoLanes(&storage, &batch);
    lane_b.resolveLoss();
    try std.testing.expectError(error.StoreFenced, result);
    try std.testing.expectEqual(@as(usize, 1), batch.items().len);
    try std.testing.expectEqual(@as(usize, 0), try configuredIndex(&two.ids, batch.items()[0].session));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
}

test "store.mysql unit admission surveys a distrusted lane before admission" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    const two = try openTwoLaneSessions(&storage, &tmp);
    defer storage.close() catch unreachable;
    storage.bindTo(&two.ids[1]).ready.distrust();
    var out: [2]model_admission_domain.AttemptAdmission = undefined;
    var batch: Store.ModelAdmissions = .{ .out = &out };
    try std.testing.expectEqual(@as(usize, 2), try admitTwoLanes(&storage, &batch));
    try expectOnePerLane(&two.ids, batch.items());
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
}

test "store.mysql cohort write binds each lane's pending admissions through the Session order index" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    const two = try openTwoLaneSessions(&storage, &tmp);
    defer storage.close() catch unreachable;
    const same_lane = try configurePendingSession(&storage, &tmp, 0, "unit-lane-c");
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{two.second.slice()}));
    const Bind = model_admission_domain.bind_admissions;
    var bytes: [Bind.Args.bufferBytes(2)]u8 = undefined;
    var rows: Bind.Args.Slice = .init(&bytes);
    rows.add(.{ .turn_id = 1, .first_admission = 1, .session = two.ids[0], .cutoff = 1 });
    rows.add(.{ .turn_id = 1, .first_admission = 1, .session = same_lane.slice()[0..change_ring.id_bytes].*, .cutoff = 1 });
    var buffer: [16384]u8 = undefined;
    const plan = try @import("../mysql_testing.zig").planStatement(&storage, Bind, .{rows.args().rows}, &buffer);
    errdefer std.debug.print("MySQL plan for the cohort bind:\n{s}", .{plan});
    try std.testing.expect(std.mem.indexOf(u8, plan, "Index range scan on admission") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan, "Table scan on admission") == null);
}

test "store.mysql registered unit admission keeps only proven Session reservations" {
    if (store_core.compiled_lanes < 2 or Store.AdmissionUnit.limit < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    const Case = enum { full, partial, stale, failed, lost };
    for (std.enums.values(Case)) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
        defer storage.close() catch {};
        const first = try configurePendingSession(&storage, &tmp, 0, "reserved-first");
        const second = try configurePendingSession(&storage, &tmp, 0, "reserved-second");
        const lane = &storage.lanes()[0];
        _ = try storage.dispatchWork(false, .fromFree(2, true));
        if (case == .stale) {
            try store_testing.handDelete(&storage, "DELETE FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{first.slice()});
            lane.hand_edits.left(store_testing.engineOf(lane).totalChanges());
        }
        if (case == .partial) lane.loss.redo_alone = true;
        if (case == .lost) store_testing.engineOf(lane).mysql.state.testing_drop = .before_commit;
        var wake = try @import("../../DispatchWake.zig").init();
        defer wake.deinit();
        var unit: @import("../lane_unit.zig").Unit = .{ .lane = lane };
        unit.attach(wake.sender());
        defer {
            unit.stop();
            unit.detach();
        }
        var prep: model_admission_domain.AdmissionPreparation = .{};
        defer prep.deinit();
        var page: historical_domain.RequestPage = .{ .binding = undefined, .active = false };
        defer if (page.isActive()) page.close();
        var settings: HistoricalSettings = undefined;
        const start: historical_domain.RequestStart = .{ .view = &page, .settings = &settings };
        const Delay = @import("../transition.zig").Delay;
        Delay.watch(store_core.GroupCommit);
        defer _ = Delay.stop();
        try std.testing.expect(try unit.admit(.message, &prep, 2, start, .{ .attempt_before_commit = case == .failed }));
        const first_id = first.slice()[0..change_ring.id_bytes].*;
        const second_id = second.slice()[0..change_ring.id_bytes].*;
        const both_reserved = lane.inbox.protected.contains(.{ .session = first_id }) and lane.inbox.protected.contains(.{ .session = second_id });
        var provisional_page = false;
        while (!unit.advance()) {
            if (unit.phase == .closing and page.isActive()) provisional_page = true;
            unit.awaitForTesting();
        }
        try std.testing.expect(both_reserved);
        const completed = unit.completion().admission;
        const lost = case == .failed;
        try std.testing.expectEqual(lost, unit.lost());
        try std.testing.expectEqual(lost, storage.isFenced());
        if (case == .failed) try std.testing.expectError(error.InjectedAttemptCommitFailure, completed.result);
        const expected: usize = switch (case) {
            .full => 2,
            .partial, .stale => 1,
            .failed, .lost => 0,
        };
        try std.testing.expectEqual(expected, lane.inbox.protected.count());
        try std.testing.expectEqual(expected, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
        if (case == .lost) {
            try std.testing.expect(provisional_page);
            try std.testing.expectEqual(0, try completed.result);
        }
        try std.testing.expectEqual(expected, completed.saved.len);
        try std.testing.expectEqual(!lost and case != .lost and case != .stale, page.isActive());
        if (page.isActive()) {
            try std.testing.expect(completed.saved[0].request_started);
            try std.testing.expectEqualDeep(completed.saved[0].permit.binding, page.binding);
        }
        if (!lost) {
            try std.testing.expectEqual(expected, try completed.result);
            try std.testing.expectEqual(case != .lost and case != .stale, lane.inbox.protected.contains(.{ .session = first_id }));
            try std.testing.expectEqual(case != .lost and case != .partial, lane.inbox.protected.contains(.{ .session = second_id }));
        }
        for (completed.saved) |answer| try std.testing.expectEqual(!lost, lane.authorized(answer.permit.binding));
    }
}

test "one or two survivors after stopped admissions take bounded selection, import and binding work" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(store_testing.HistoryStats)) |stats| {
                for ([_]usize{ 1, 2 }) |survivors| {
                    errdefer std.debug.print("survivors {d}\n", .{survivors});
                    const small = try measure(case, stats, 1, survivors);
                    for ([_]usize{ 32, 512 }) |n| {
                        const large = try measure(case, stats, n, survivors);
                        const bound: store_testing.WorkBound = switch (case.engine) {
                            .sqlite => .{ .ceiling = 3_500, .allowance = 640 },
                            .mysql => .{ .ceiling = 448, .allowance = 256 },
                        };
                        for (small, large, [_][]const u8{ "selection", "kept", "opening", "binding", "readiness" }) |a, b, name| try bound.check(case, stats, name, a, b);
                    }
                }
            }
        }

        fn measure(case: *store_testing.Case, stats: store_testing.HistoryStats, n: usize, survivors: usize) ![5]u64 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "prefix-config");
            const id = session.slice()[0..change_ring.id_bytes].*;
            try submitTestMessage(&storage, &tmp, "initial", "initial", &id, "initial");
            const initial = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try shared_fixtures.settleMessagesForTesting(&storage, &tmp, initial, 1, false, null);
            try store_testing.HistoryStats.beforeSeed(&storage);
            defer store_testing.HistoryStats.restore(&storage);
            if (n > 1) {
                try store_testing.withoutForeignKeys(&storage, "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,source_kind) " ++
                    "WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i<?1) " ++
                    "SELECT i+1,?2,i+2,content_id,102+i,1,1 FROM seq JOIN admission a ON a.admission_id=1", .{ n - 1, &id });
            }
            try store_testing.reloadIdentities(&storage);
            try submitTestMessage(&storage, &tmp, "last", "last", &id, "discard");
            var stop = try completeSessionStop("prefix-stop", &id);
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try submitTestMessage(&storage, &tmp, "survivor", "survivor", &id, "survivor");
            if (survivors == 2) try submitTestMessage(&storage, &tmp, "second", "second", &id, "alsohere");
            const peer = try configureTestSession(&storage, "peer-config");
            try submitTestMessage(&storage, &tmp, "peer", "peer", peer.slice(), "peer");
            try stats.apply(&storage);
            const survivor = try store_testing.queryU64(&storage, "SELECT admission_id FROM admission WHERE command_key='survivor'", .{});
            const last = if (survivors == 2) try store_testing.queryU64(&storage, "SELECT admission_id FROM admission WHERE command_key='second'", .{}) else survivor;
            var costs: [5]u64 = undefined;
            var work: store_testing.ReadWork = .{};
            defer work.cancel();
            var ready: [1]?ready_set.Readiness = undefined;
            try work.begin(case, &storage);
            try agreedReadiness(&storage, &.{id}, &ready);
            costs[4] = try work.finish();
            try std.testing.expectEqual(survivor, ready[0].?.message.?);
            try work.begin(case, &storage);
            const selection = (try agreedSelection(&storage, .message, &id)).?;
            costs[0] = try work.finish();
            try std.testing.expectEqual(survivor, selection.first_admission.get());
            try std.testing.expectEqual(last, selection.cutoff.get());
            try std.testing.expectEqual(survivors, selection.selected);
            try std.testing.expectEqual(8 * survivors, selection.message_bytes);
            {
                const entry = try store_core.enter(storage.testingLane(), .none);
                defer entry.release();
                var reader: reads_domain.ReadAccess = .open(&entry);
                defer reader.deinit();
                const kept = @import("../domain/import_open.zig").kept_item;
                var covered: kept.Result = undefined;
                try work.begin(case, &storage);
                reader.read(kept, .{ .session = &id, .first_kept = 1, .key = "peer" }, &covered);
                try reader.run();
                costs[1] = try work.finish();
                try std.testing.expectEqual(survivors, covered.covered);
                try std.testing.expectEqual(last, covered.cutoff.?.get());
                try std.testing.expectEqual(8 * survivors, covered.message_bytes);
                const opening = model_admission_domain.imported_opening;
                var facts: opening.Result = undefined;
                try work.begin(case, &storage);
                reader.read(opening, .{ .session = &id, .tool_set_id = 1 }, &facts);
                try reader.run();
                costs[2] = try work.finish();
                try std.testing.expectEqual(survivors, facts.?.queued);
                try std.testing.expectEqual(survivor, facts.?.first_queued.?.get());
                try std.testing.expectEqual(last, facts.?.last_queued.?.get());
                try std.testing.expectEqual(8 * survivors, facts.?.message_bytes);
            }
            storage.testing_oracles = false;
            costs[3] = try MeasuredWrite(model_admission_domain.bind_admissions).measureCount(case, &storage, .{ .session = id, .turn_id = initial.turn_id, .first_admission = survivor, .cutoff = last }, survivors);
            try std.testing.expectEqual(initial.turn_id, try store_testing.queryU64(&storage, "SELECT turn_id FROM admission WHERE admission_id=?1", .{survivor}));
            try std.testing.expectEqual(n, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{&id}));
            try std.testing.expectEqual(initial.turn_id, try store_testing.queryU64(&storage, "SELECT turn_id FROM admission WHERE admission_id=?1", .{last}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{peer.slice()}));
            return costs;
        }
    }.run);
}

test "Attempt admission leaves out a Session whose stored value the database refuses" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            inline for (.{
                .{ "UPDATE session_state SET next_position=9223372036854775807 WHERE session_ref=?1", true },
                .{ "UPDATE admission SET content_id=999999 WHERE session_ref=?1", true },
                .{ "DELETE FROM content WHERE content_id IN (SELECT content_id FROM admission WHERE session_ref=?1)", true },
                .{ "UPDATE admission SET admission_id=admission_id+100 WHERE session_ref=?1", false },
                .{ "UPDATE session SET tool_set_id=999999 WHERE session_ref=?1", false },
                .{ "UPDATE session_revision SET reasoning_effort='?' WHERE session_ref=?1", false },
                .{ "UPDATE session SET reasoning_effort='?' WHERE session_ref=?1", true },
                .{ "UPDATE session_state SET effort_override='?' WHERE session_ref=?1", true },
                .{ "UPDATE session_revision SET instructions_updated=0 WHERE session_ref=?1", true },
            }) |row| {
                const damage, const excluded = row;
                inline for (.{ 1, 2 }) |width| {
                    errdefer std.debug.print("damage: {s} width {d}\n", .{ damage, width });
                    try check(case, damage, width, excluded);
                }
            }
        }

        fn check(case: *store_testing.Case, comptime damage: [:0]const u8, width: usize, excluded: bool) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (store_testing.refusesDamage(&storage, damage)) return;
            const damaged = try shared_fixtures.configureTestSessionWithMode(&storage, "damaged", "bypass");
            var patch: wire_request.ConfigureCommand = .{};
            try patch.key.set("damaged-instructions");
            try patch.session.set(damaged.slice());
            patch.configuration.instructions = try testingBytesContent(&tmp, "damaged-instruction", "an instruction");
            defer patch.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
            try submitTestMessage(&storage, &tmp, "damaged-input", "damaged-input", damaged.slice(), "first");
            const healthy = try shared_fixtures.configureTestSessionWithMode(&storage, "healthy", "bypass");
            try submitTestMessage(&storage, &tmp, "healthy-input", "healthy-input", healthy.slice(), "second");
            try store_testing.handDelete(&storage, damage, .{damaged.slice()});
            storage.bindToRef(healthy.slice()).ready.distrust();

            const mapped = try @import("../../os/pages.zig").Mapped(model_admission_domain.AdmissionPreparation).map();
            defer mapped.unmap();
            mapped.value.init();
            defer mapped.value.deinit();
            var out: [2]model_admission_domain.AttemptAdmission = undefined;
            var batch: Store.ModelAdmissions = .{ .out = out[0..width] };
            var healthy_admitted = false;
            var damaged_admitted = false;
            for (0..4) |_| {
                const count = try storage.admitModelBatch(.message, .{}, null, mapped.value, &batch);
                try std.testing.expect(!storage.isFenced());
                for (out[0..count]) |admitted| {
                    if (std.mem.eql(u8, &admitted.session, healthy.slice())) healthy_admitted = true else damaged_admitted = true;
                }
            }
            try std.testing.expect(healthy_admitted);
            try std.testing.expectEqual(excluded, !damaged_admitted);
            if (!excluded) return;
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE session_ref=?1", .{damaged.slice()}));
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE session_ref=?1", .{damaged.slice()}));
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1", .{damaged.slice()}));
        }
    }.run);
}

test "a model output save for damaged rows answers SessionDamaged without fencing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            inline for (.{
                "UPDATE session_state SET effort_first='?' WHERE session_ref=?1",
                "UPDATE session_state SET effort_last='?' WHERE session_ref=?1",
                "UPDATE session_state SET effort_override='' WHERE session_ref=?1",
                "UPDATE turn SET turn_id=turn_id+100 WHERE session_ref=?1",
            }) |damage| {
                errdefer std.debug.print("damage: {s}\n", .{damage});
                try check(case, damage);
            }
        }

        fn check(case: *store_testing.Case, comptime damage: [:0]const u8) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (store_testing.refusesDamage(&storage, damage)) return;
            const damaged = try shared_fixtures.configureTestSessionWithMode(&storage, "damaged", "bypass");
            try submitTestMessage(&storage, &tmp, "damaged-input", "damaged-input", damaged.slice(), "first");
            const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            const healthy = try shared_fixtures.configureTestSessionWithMode(&storage, "healthy", "bypass");
            try submitTestMessage(&storage, &tmp, "healthy-input", "healthy-input", healthy.slice(), "second");
            const second = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try store_testing.handDelete(&storage, damage, .{damaged.slice()});
            const calls = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            try std.testing.expectError(error.SessionDamaged, settleCallsForTesting(&storage, &tmp, first, "damaged-output", &calls));
            try std.testing.expect(!storage.isFenced());
            try settleCallsForTesting(&storage, &tmp, second, "healthy-output", &calls);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a prefix seal save for a damaged label answers SessionDamaged without fencing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            inline for (.{
                "UPDATE session SET label='' WHERE session_ref=?1",
            }) |damage| {
                errdefer std.debug.print("damage: {s}\n", .{damage});
                try check(case, damage);
            }
        }

        fn check(case: *store_testing.Case, comptime damage: [:0]const u8) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (store_testing.refusesDamage(&storage, damage)) return;
            const damaged = try shared_fixtures.configureTestSessionWithMode(&storage, "damaged", "bypass");
            try submitTestMessage(&storage, &tmp, "damaged-input", "damaged-input", damaged.slice(), "first");
            const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            const healthy = try shared_fixtures.configureTestSessionWithMode(&storage, "healthy", "bypass");
            try submitTestMessage(&storage, &tmp, "healthy-input", "healthy-input", healthy.slice(), "second");
            const second = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            const first_head = try storage.attemptHeadForTesting(first);
            const second_head = try storage.attemptHeadForTesting(second);
            try store_testing.handDelete(&storage, damage, .{damaged.slice()});
            const seal: historical_domain.PrefixSeal = .{ .anchor = null, .admission_position = 1, .span_length = 1, .digest = @splat(1), .binding = @splat(2) };
            try std.testing.expectError(error.SessionDamaged, storage.recordPrefixSeal(first, first_head, &seal));
            try std.testing.expect(!storage.isFenced());
            try storage.recordPrefixSeal(second, second_head, &seal);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a Session stop over damaged operation rows leaves the Store open" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            inline for (.{
                "DELETE FROM model_call WHERE session_ref=?1",
                "UPDATE model_call SET operation_id=operation_id+100 WHERE session_ref=?1",
                "UPDATE action_operation SET parent_operation_id=parent_operation_id+100 WHERE session_ref=?1",
                "UPDATE turn SET operation_id=(SELECT max(operation_id) FROM model_call) WHERE session_ref=?1",
            }) |damage| {
                errdefer std.debug.print("damage: {s}\n", .{damage});
                try check(case, damage);
            }
        }

        fn check(case: *store_testing.Case, comptime damage: [:0]const u8) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (store_testing.refusesDamage(&storage, damage)) return;
            const damaged = try shared_fixtures.configureTestSessionWithMode(&storage, "damaged", "bypass");
            try submitTestMessage(&storage, &tmp, "damaged-input", "damaged-input", damaged.slice(), "first");
            const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            const calls = [_]TestingCall{.{ .item_id = "item", .name = "bash", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{\\\"command\\\":\\\"true\\\"}", .decoded_arguments = "{\"command\":\"true\"}" }};
            try settleCallsForTesting(&storage, &tmp, first, "damaged-output", &calls);
            const healthy = try shared_fixtures.configureTestSessionWithMode(&storage, "healthy", "bypass");
            try submitTestMessage(&storage, &tmp, "healthy-input", "healthy-input", healthy.slice(), "second");
            const running = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try std.testing.expectEqualStrings(healthy.slice(), &running.session);
            try store_testing.handDelete(&storage, damage, .{damaged.slice()});
            storage.testing_oracles = false;
            var stop = try shared_fixtures.completeSessionStop("damaged-stop", damaged.slice());
            const reply = storage.stopSession(&stop, .{});
            try std.testing.expect(!storage.isFenced());
            try std.testing.expect(reply == .accepted or reply == .session_damaged);
            var other = try shared_fixtures.completeSessionStop("healthy-stop", healthy.slice());
            try std.testing.expectEqual(running.operation_id, storage.stopSession(&other, .{}).accepted.interrupted_operation_id);
        }
    }.run);
}

test "a Turn renumbered past the newest keeps its chat out of admission instead of compacting it again and again" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "damaged", "bypass");
            try submitTestMessage(&storage, &tmp, "first", "first", session.slice(), "first");
            const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try store_testing.settleAnswerTestTurn(&storage, &tmp, first, "first-output", &.{.{ .encoded = "ok", .decoded = "ok" }});
            try store_testing.handDelete(&storage, "UPDATE turn SET turn_id=turn_id+1000 WHERE session_ref=?1", .{session.slice()});
            try submitTestMessage(&storage, &tmp, "second", "second", session.slice(), "second");
            storage.bindToRef(session.slice()).ready.distrust();
            storage.testing_oracles = false;
            try std.testing.expectEqual(null, try storage.admitModelAttempt(.message, .{}));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}
