const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const action_domain = @import("../domain/action.zig");
const content_domain = @import("../domain/content.zig");
const historical_domain = @import("../domain/historical.zig");
const store_testing = @import("../testing.zig");
const ActiveOperationFilter = action_domain.ActiveOperationFilter;
const ActionExecutionInput = action_domain.ActionExecutionInput;
const ContentReader = content_domain.ContentReader;
const HistoricalEntryKind = historical_domain.HistoricalEntryKind;
const HistoricalSettings = historical_domain.HistoricalSettings;
const TestingPage = store_testing.TestingPage;
const ModelOperationKind = historical_domain.ModelOperationKind;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const settleCompactionForTesting = store_testing.settleCompactionForTesting;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const submitTestMessage = store_testing.submitTestMessage;
const EntryPoint = shared_fixtures.EntryPoint;
const RoundMeter = shared_fixtures.RoundMeter;
const TestingCall = shared_fixtures.TestingCall;
const ViewRounds = shared_fixtures.ViewRounds;
const completeSessionStop = shared_fixtures.completeSessionStop;
const configureTestSessionAsk = shared_fixtures.configureTestSessionAsk;
const expectContent = shared_fixtures.expectContent;
const nextTestingItem = shared_fixtures.nextTestingItem;
const round_budgets = shared_fixtures.round_budgets;
const pass_budgets = shared_fixtures.pass_budgets;
const keepsPassBudget = shared_fixtures.keepsPassBudget;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const settleCallsForTestingWithFaults = shared_fixtures.settleCallsForTestingWithFaults;
const testingAgentSpec = shared_fixtures.testingAgentSpec;
const testingHostToolRecords = shared_fixtures.testingHostToolRecords;
const testingSessionList = shared_fixtures.testingSessionList;
const testingSessionReport = shared_fixtures.testingSessionReport;

test "MySQL round shape subtracts the entry baseline from every component" {
    const Shape = RoundMeter.QueryShape;
    const before: Shape = .{ .queries = 100, .access_passes = 10, .identity_passes = 4, .content_queries = 7, .controls = 12, .prefix_only = 3 };
    const after: Shape = .{ .queries = 109, .access_passes = 12, .identity_passes = 5, .content_queries = 10, .controls = 14, .prefix_only = 4 };
    const delta = after.since(before);
    try std.testing.expectEqual(@as(u64, 2), delta.access_passes);
    try std.testing.expectEqual(@as(u64, 1), delta.identity_passes);
    try std.testing.expectEqual(@as(u64, 3), delta.content_queries);
    try std.testing.expectEqual(@as(u64, 2), delta.controls);
    try std.testing.expectEqual(@as(u64, 1), delta.prefix_only);
    try std.testing.expectEqual(@as(u64, 9), delta.queries);
    try std.testing.expectEqual(delta.expected(), delta.queries);
}

test "SH-110 a pass budget holds only at its exact passes, and pins every Session list entry point" {
    for ([_]EntryPoint{ .readSessionList, .readArchivedWindow, .readChangedSessionList }) |point| {
        const budget = pass_budgets.get(point) orelse return error.ListPointUnpinned;
        try std.testing.expect(keepsPassBudget(point, .{ .access_passes = budget }));
        try std.testing.expect(!keepsPassBudget(point, .{ .access_passes = budget + 1 }));
        try std.testing.expect(!keepsPassBudget(point, .{ .access_passes = budget - 1 }));
    }
    try std.testing.expect(pass_budgets.get(.configure) == null);
    try std.testing.expect(keepsPassBudget(.configure, .{ .access_passes = 99 }));
}

test "creating configuration with a receipt keeps the configure round budget" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const create = try completeConfiguration("budget-create-receipt", "", workspace, "model-a");
            var receipt: @import("../../creation_receipt.zig").Configuration = undefined;
            var meter: RoundMeter = .{ .storage = &storage };
            meter.start();
            const reply = try storage.configureInto(&create, &receipt, .{});
            try meter.stop(.configure);
            try std.testing.expect(reply == .accepted and reply.accepted.configuration != null);
            const measured = meter.measured.get(.configure).?;
            try std.testing.expectEqual(round_budgets.get(.configure), measured.rounds);
            if (case.engine == .mysql) try std.testing.expectEqual(measured.shape.expected(), measured.shape.queries);
        }
    }.run);
}

test "creating Message with a receipt keeps the no-output creation rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const settings = try completeConfiguration("budget-message-settings", "", workspace, "model-a");
            var message: wire_request.MessageCommand = .{ .configuration = settings.configuration };
            message.text = try shared_fixtures.testingBytesContent(&tmp, "budget-message-input", "initial");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            try message.key.set("budget-message-warmup");
            try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
            var meter: RoundMeter = .{ .storage = &storage };
            try message.key.set("budget-message-no-receipt");
            meter.start();
            const without = storage.submitMessageWithModel(&message, null, .{});
            try meter.stop(.submitMessageWithModel);
            try std.testing.expect(without == .accepted and without.accepted.configuration == null);
            const baseline = meter.measured.get(.submitMessageWithModel).?;
            var receipt: @import("../../creation_receipt.zig").Configuration = undefined;
            try message.key.set("budget-message-with-receipt");
            var receipt_meter: RoundMeter = .{ .storage = &storage };
            receipt_meter.start();
            const with = storage.submitMessageWithModelInto(&message, null, &receipt, .{});
            try receipt_meter.stop(.submitMessageWithModel);
            try std.testing.expect(with == .accepted and with.accepted.configuration != null);
            const measured = receipt_meter.measured.get(.submitMessageWithModel).?;
            try std.testing.expectEqual(baseline.rounds, measured.rounds);
            try std.testing.expectEqual(baseline.content_rounds, measured.content_rounds);
            if (case.engine == .mysql) try std.testing.expectEqual(measured.shape.expected(), measured.shape.queries);
        }
    }.run);
}
