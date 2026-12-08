const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const action_domain = @import("../domain/action.zig");
const command_domain = @import("../domain/command.zig");
const historical_domain = @import("../domain/historical.zig");
const model_admission_domain = @import("../domain/model_admission.zig");
const model_settlement_domain = @import("../domain/model_settlement.zig");
const store_testing = @import("../testing.zig");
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
const testingBytesContent = shared_fixtures.testingBytesContent;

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

test "a Turn whose continuation was never recorded fences the Store" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "unrecorded-config");
            try submitTestMessage(&storage, &tmp, "unrecorded", "unrecorded", session.slice(), "start");
            const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            const calls = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            try settleCallsForTesting(&storage, &tmp, first, "unrecorded-metadata", &calls);
            try store_testing.exec(&storage, "UPDATE turn SET continuation_operation_id=NULL", .{});
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectError(error.CorruptStore, storage.admitModelAttempt(.tool_continuation, .{}));
            try std.testing.expect(storage.isFenced());
        }
    }.run);
}

test "a continuation recorded for a Turn waiting on its tool results fences the Store" {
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
            try store_testing.exec(&storage, "UPDATE turn SET continuation_operation_id=operation_id", .{});
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectError(error.CorruptStore, storage.admitModelAttempt(.tool_continuation, .{}));
            try std.testing.expect(storage.isFenced());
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
                slot_changes: u64 = 0,
                observed_open: bool = true,
                model: ?AttemptBinding = null,
                action: ?ActionAttemptBinding = null,
                failure: ?anyerror = null,
                faults: Faults = .{},

                pub fn now(_: *@This()) std.Io.Clock.Timestamp {
                    return .now(std.testing.io, .awake);
                }
                pub fn noteLifecycleOpportunity(_: *@This()) void {}
                pub fn consumeControlHint(_: *@This()) bool {
                    return false;
                }
                pub fn releasePauses(_: *@This()) u64 {
                    return 0;
                }
                pub fn commitGeneration(self: *@This()) u64 {
                    return self.storage.commitGeneration();
                }
                pub fn controlGeneration(self: *@This()) u64 {
                    return self.storage.controlGeneration();
                }
                pub fn slotChanges(self: *@This()) u64 {
                    if (self.observed_open != self.preparation_open) self.slot_changes += 1;
                    self.observed_open = self.preparation_open;
                    return self.slot_changes;
                }
                pub fn reconcileControls(_: *@This()) void {}
                pub fn advanceDurableLaunches(_: *@This()) bool {
                    return false;
                }

                pub fn advanceBashPreparation(_: *@This()) bool {
                    return false;
                }
                pub fn advanceLiveBash(_: *@This()) bool {
                    return false;
                }
                pub fn advanceRetainedCleanup(_: *@This(), _: std.Io.Clock.Timestamp, _: *std.Io.Clock.Timestamp) bool {
                    return false;
                }
                pub fn dispatchFenced(self: *@This()) bool {
                    return self.storage.isFenced();
                }
                pub fn freeSlots(_: *@This()) usize {
                    return 1;
                }
                pub fn dispatchCapacity(self: *@This()) turn.DispatchCapacity {
                    return .fromFree(self.freeSlots(), false);
                }
                pub fn providerConfigured(_: *@This()) bool {
                    return true;
                }
                pub fn bashPreparationOpen(_: *@This()) bool {
                    return true;
                }
                pub fn modelPreparationOpen(self: *@This()) bool {
                    return self.preparation_open;
                }
                pub fn recoverUncertainAction(_: *@This()) error{Fence}!bool {
                    return false;
                }
                pub fn recoverExhaustedRetry(_: *@This()) error{Fence}!bool {
                    return false;
                }
                pub fn runCoreAction(_: *@This()) turn.Admission {
                    return .no_work;
                }
                pub fn admitBash(self: *@This()) turn.Admission {
                    var admission = (self.storage.admitNextActionAttempt(self.dispatchCapacity(), 1000, self.faults) catch |err| {
                        self.failure = err;
                        return .retry_later;
                    }) orelse return .no_work;
                    self.action = admission.permit.consume() catch unreachable;
                    return .admitted;
                }
                pub fn scanWork(self: *@This(), paused: bool, capacity: turn.DispatchCapacity) error{Fence}!turn.Work {
                    const found = self.storage.dispatchWork(paused, capacity) catch |err| {
                        self.failure = err;
                        return error.Fence;
                    };
                    return .{ .core = found.core, .mcp = found.mcp, .bash = found.bash, .message = found.message, .tool_continuation = found.tool_continuation, .retry = found.retry, .retry_waiting = found.retry_waiting };
                }
                pub fn scheduledRetry(_: *const @This()) turn.ScheduledRetry {
                    return .unknown;
                }
                pub fn publishRetryCrossings(_: *@This(), _: u64, _: u64) error{Fence}!turn.DeadlineRead {
                    unreachable;
                }
                pub fn appCallWaits(self: *const @This()) u64 {
                    return self.storage.appCallWaits();
                }
                pub fn nextAppCallDue(self: *@This()) error{Fence}!?u64 {
                    return self.storage.nextAppCallDue() catch |err| {
                        self.failure = err;
                        return error.Fence;
                    };
                }
                pub fn appLineCloses(_: *const @This()) u64 {
                    return 0;
                }
                pub fn cutOffAppCall(_: *@This()) error{Fence}!bool {
                    return false;
                }
                pub fn expireAppCall(self: *@This(), now_ms: u64) error{Fence}!bool {
                    return self.storage.expireAppCall(now_ms, self.faults) catch |err| {
                        self.failure = err;
                        return error.Fence;
                    };
                }
                pub fn unixMilliseconds(_: *const @This()) ?u64 {
                    return null;
                }

                pub fn admitRetry(self: *@This()) turn.Admission {
                    var admission = (self.storage.tryAdmitNextModelRetry(.empty(), self.faults, null) catch |err| {
                        self.failure = err;
                        return .retry_later;
                    }) orelse return .no_work;
                    self.model = admission.permit.consume() catch unreachable;
                    return .admitted;
                }
                fn admit(self: *@This(), kind: ModelAdmissionKind) turn.Admission {
                    var admission = (self.storage.admitModelAttempt(kind, self.faults) catch |err| {
                        self.failure = err;
                        return .retry_later;
                    }) orelse return .no_work;
                    self.model = admission.permit.consume() catch unreachable;
                    return .admitted;
                }
                pub fn turnsPaused(_: *@This()) bool {
                    return false;
                }
                pub fn pendingModelAdmission(_: *const @This()) ?turn.PendingModelAdmission {
                    return null;
                }
                pub fn advanceModelAdmission(_: *@This()) bool {
                    return false;
                }
                pub fn admitNewModel(self: *@This(), paused: bool) turn.Admission {
                    return self.admit(if (paused) .open_turn_message else .message);
                }
                pub fn admitToolContinuation(self: *@This()) turn.Admission {
                    return self.admit(.tool_continuation);
                }
                pub fn hasTransport(_: *@This()) bool {
                    return false;
                }
                pub fn hasBash(_: *@This()) bool {
                    return false;
                }
                pub fn driveTransport(_: *@This()) error{Fence}!void {}
                pub fn serviceOneCompletion(_: *@This()) bool {
                    return false;
                }
                pub fn modelPreparationAllowance(_: *@This()) turn.Allowance {
                    return .{ .bytes = 1, .items = 1 };
                }
                pub fn advanceModelPreparation(_: *@This(), _: usize, _: usize) bool {
                    return false;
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
            var state: turn.State = .{};
            var context = Context{ .storage = &storage, .faults = .{ .attempt_before_commit = true } };
            _ = turn.run(&state, &context);
            try std.testing.expectEqual(error.InjectedAttemptCommitFailure, context.failure.?);
            try std.testing.expect(context.model == null and context.action == null);
            try std.testing.expect(storage.isFenced());
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            context.faults = .{};
            context.failure = null;
            _ = turn.run(&state, &context);
            try std.testing.expectEqual(@as(?anyerror, null), context.failure);
            const sender = context.model.?;
            try std.testing.expect(sender.turn_id != peer.turn_id);
            const bash_calls = [_]TestingCall{.{ .item_id = "bash-item", .name = "bash", .encoded_call_id = "bash-call", .decoded_call_id = "bash-call", .encoded_arguments = "{\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}" }};
            try settleCallsForTesting(&storage, &tmp, sender, "sender-result", &bash_calls);
            context.model = null;
            context.preparation_open = false;
            _ = turn.run(&state, &context);
            try std.testing.expectEqual(@as(?anyerror, null), context.failure);
            try std.testing.expectEqual(sender.operation_id, context.action.?.parent_operation_id);
            _ = try storage.settleActionAttempt(context.action.?, .succeeded, "sent", .{});
            context.preparation_open = true;
            _ = turn.run(&state, &context);
            try std.testing.expectEqual(@as(?anyerror, null), context.failure);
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
            var sustained_state: turn.State = .{};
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
                sustained_state.last_retry_poll = null;
                _ = turn.run(&sustained_state, &sustained_context);
                try std.testing.expectEqual(@as(?anyerror, null), sustained_context.failure);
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

test "runnable discovery fences structurally incomplete current tool calls" {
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
                try std.testing.expectError(error.CorruptStore, storage.admitNextModelAttempt(.{}));
                try std.testing.expect(storage.isFenced());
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
            try std.testing.expectEqual(command_domain.AgentDelivery.failed, try storage.deliverAgentMessage(call.binding, "zzzzzz", "hi", .{}));
            try std.testing.expect(!(try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true })).core);
            _ = (try WorkParity.model(&storage, .tool_continuation)).?;
            try WorkParity.idle(&storage);

            const child = try configureTestSession(&storage, "parity-child");
            try store_testing.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ caller.slice(), child.slice() });
            try submitTestMessage(&storage, &tmp, "parity-child-task", "parity-child-task", child.slice(), "work");
            _ = (try WorkParity.model(&storage, .message)).?;
            var stop = try completeSessionStop("parity-stop", caller.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expect((try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true })).core);
            try WorkParity.core(&storage);
        }
    }.run);
}

test "the dispatch work read fences a Store whose blocked Operations are malformed, as an empty admission does" {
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
                        try store_testing.exec(&storage, "UPDATE turn SET continuation_operation_id=NULL", .{});
                    },
                    .premature => {
                        try settleTwoActionsForTesting(&storage, &tmp, first, "malformed-config");
                        try store_testing.exec(&storage, "UPDATE turn SET continuation_operation_id=operation_id", .{});
                    },
                }
                try std.testing.expect(!storage.isFenced());
                try std.testing.expectError(error.CorruptStore, storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true }));
                try std.testing.expect(storage.isFenced());
            }
        }
    }.run);
}

test "an admission that selects nothing fences a Store whose blocked Operations are malformed" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Malformed = enum { unrecorded, premature };
            for (std.enums.values(Malformed)) |malformed| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSessionAsk(&storage, "malformed-admission");
                try submitTestMessage(&storage, &tmp, "malformed", "malformed", session.slice(), "start");
                const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                switch (malformed) {
                    .unrecorded => {
                        const calls = [_]TestingCall{.{ .item_id = "item", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
                        try settleCallsForTesting(&storage, &tmp, first, "malformed-metadata", &calls);
                        try store_testing.exec(&storage, "UPDATE turn SET continuation_operation_id=NULL", .{});
                    },
                    .premature => {
                        try settleTwoActionsForTesting(&storage, &tmp, first, "malformed-admission");
                        try store_testing.exec(&storage, "UPDATE turn SET continuation_operation_id=operation_id", .{});
                    },
                }
                try std.testing.expect(!storage.isFenced());
                try std.testing.expectError(error.CorruptStore, storage.admitModelAttempt(.message, .{}));
                try std.testing.expect(storage.isFenced());
            }
        }
    }.run);
}

test "an admission that selects nothing fences a Store whose blocked Operation's calls fail the tool outcome rule" {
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
            // A call now sits on the kind-3 item that proposes it, so an item of another kind cannot hold one (#2369).
            // The nearest damage is a kind-3 item whose call was never written, which no Settlement leaves behind.
            try store_testing.withoutForeignKeys(&storage, "UPDATE model_output_item SET " ++ store_testing.unwritten_call_set ++ " WHERE item_kind=3", .{});
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectError(error.CorruptStore, storage.admitModelAttempt(.message, .{}));
            try std.testing.expect(storage.isFenced());
        }
    }.run);
}

test "an admission that selects nothing reads a blocked Operation's calls in a round of their own" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var rounds = storage.testing_content_work.rounds;
            try std.testing.expect(try storage.admitModelAttempt(.message, .{}) == null);
            if (!case.rerun) try std.testing.expectEqual(rounds + 2, storage.testing_content_work.rounds);
            const session = try configureTestSessionAsk(&storage, "blocked-admission");
            try submitTestMessage(&storage, &tmp, "blocked", "blocked", session.slice(), "start");
            const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, first, "blocked-admission");
            rounds = storage.testing_content_work.rounds;
            try std.testing.expect(try storage.admitModelAttempt(.message, .{}) == null);
            if (!case.rerun) try std.testing.expectEqual(rounds + 3, storage.testing_content_work.rounds);
            try std.testing.expect(!storage.isFenced());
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

test "an admission's commit reads the first history round from where its caller remembers the Session resuming, and a stale memory costs only that round" {
    try store_testing.forEachEngine(struct {
        const Variant = enum { right, no_memory, other_position, other_cursor, other_base, other_tools };

        const Memory = struct {
            session: []const u8,
            resume_from: ?historical_domain.Resume,

            fn of(context: *anyopaque, session: []const u8) ?historical_domain.Resume {
                const memory: *const Memory = @ptrCast(@alignCast(context));
                return if (std.mem.eql(u8, memory.session, session)) memory.resume_from else null;
            }
        };

        fn walk(view: *TestingPage, after: u64, cursor: u64, buffer: []u8) ![]const u8 {
            while (!try view.validateOutputsStep()) {}
            _ = try view.coverage();
            view.expectTools(.all);
            if (after != 0) view.resumeToolGroups(cursor);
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
                _ = try walk(&last, 0, 0, &scratch);
                var end: u64 = 0;
                while (try last.nextEntry(end)) |entry| end = entry.position;
                const right: historical_domain.Resume = .{
                    .after_position = end,
                    .group_cursor = last.toolGroupCursor(),
                    .keys = last.resumeKeys(),
                    .tool_set = last.currentDeclaration().tool_set_id,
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
                    .other_cursor => remembered.group_cursor += 1,
                    .other_base => remembered.keys.base += 1,
                    .other_tools => remembered.tool_set += 1,
                }
                var memory: Memory = .{ .session = session.slice(), .resume_from = if (variant == .no_memory) null else remembered };
                var view: TestingPage = undefined;
                var settings: HistoricalSettings = undefined;
                const admitted = (try storage.admitModelAttemptInto(.message, .{}, .{
                    .view = view.pageFor(&storage),
                    .settings = &settings,
                    .remembered = .{ .context = &memory, .of = Memory.of },
                })).?;
                binding = admitted.permit.binding;
                if (!case.rerun) try std.testing.expectEqual(case.engine == .mysql, admitted.request_started);
                if (!admitted.request_started) view.open(&storage, binding);
                defer view.close();
                const after = if (variant == .other_position) 0 else right.after_position;
                const rounds = ViewRounds.start(&storage);
                try view.settings(&settings);
                var buffer: [8 * 1024]u8 = undefined;
                const read = try walk(&view, after, right.group_cursor, &buffer);
                const ahead: u16 = if (!admitted.request_started) 2 else if (variant == .right) 0 else 1;
                try std.testing.expectEqual(ahead, rounds.taken().rounds);

                var plain_view: TestingPage = undefined;
                var plain_settings: HistoricalSettings = undefined;
                plain_view.open(&storage, binding);
                defer plain_view.close();
                try plain_view.settings(&plain_settings);
                var plain_buffer: [8 * 1024]u8 = undefined;
                try std.testing.expectEqualStrings(try walk(&plain_view, after, right.group_cursor, &plain_buffer), read);
                try std.testing.expect(std.mem.indexOf(u8, read, "follow-up") != null);
                try std.testing.expect(std.mem.indexOf(u8, read, "tool ") != null);
                try std.testing.expectEqual(plain_view.toolGroupCursor(), view.toolGroupCursor());
            }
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
                try store_testing.exec(&storage, "UPDATE model_call SET admission_position=100000 WHERE resolution_code IS NULL; UPDATE session SET next_position=100001", .{});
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
                try std.testing.expectEqual(command_domain.AgentDelivery.delivered, try storage.deliverAgentMessage(send, session.slice(), "Inspect the report", .{}));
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
