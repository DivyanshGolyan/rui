const opening = @import("../opening.zig");
const shared_fixtures = @import("../sqlite_tests.zig");
const tests = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const tool_defs = @import("../../tools.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const action_domain = @import("../domain/action.zig");
const action_task = @import("../domain/action_task.zig");
const DispatchCapacity = action_domain.Capacity;
const sqlite = @import("../sqlite.zig");
const store_testing = @import("../testing.zig");
const c = sqlite.c;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCall = tests.TestingCall;
const completeSessionStop = tests.completeSessionStop;
const settleCallsForTesting = tests.settleCallsForTesting;
const settleMessagesForTesting = tests.settleMessagesForTesting;
const testingSessionReport = tests.testingSessionReport;
const testingStoreToolSet = store_testing.testingStoreToolSet;
const mcp_record = shared_fixtures.mcp_record;
const mcp_records = shared_fixtures.mcp_records;
const mcp_tool_set = shared_fixtures.mcp_tool_set;

test "MCP Actions follow ask and bypass permission and continue after resolution" {
    for ([_][]const u8{ "ask", "bypass" }) |mode| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStoreToolSet(&storage, &tmp, std.testing.io, &mcp_tool_set);
        defer storage.close() catch unreachable;
        var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
        var command = try completeConfiguration("mcp-permission-config", "", workspace, "model-a");
        command.configuration.tools = try .of(&.{ "bash", "fetch_page" });
        command.configuration.permission_mode.state = .value;
        try command.configuration.permission_mode.value.set(mode);
        const reply = try storage.configure(&command, .{});
        try std.testing.expect(reply == .accepted);
        const session = reply.accepted.session;
        try submitTestMessage(&storage, &tmp, "mcp-permission-message", "mcp-permission-message", session.slice(), "fetch");
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        var update: wire_request.ConfigureCommand = .{};
        try update.key.set("mcp-permission-remove");
        update.session = session;
        update.configuration.tools = try .of(&.{"bash"});
        try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
        const calls = [_]TestingCall{
            .{ .item_id = "item-1", .name = "fetch_page", .encoded_call_id = "call-1", .decoded_call_id = "call-1", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            .{ .item_id = "item-2", .name = "fetch_page", .encoded_call_id = "call-2", .decoded_call_id = "call-2", .encoded_arguments = "{", .decoded_arguments = "{" },
        };
        try settleCallsForTesting(&storage, &tmp, binding, "mcp-permission-metadata", &calls);
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_ordinal=0 AND rejection_code IS NULL AND action_kind=1", .{}));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_ordinal=1 AND rejection_code='invalid_arguments' AND action_kind IS NULL", .{}));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE tool_kind=1 AND bash_timeout_override_ms IS NULL AND attempt_ordinal=0 AND resolution_code IS NULL", .{}));
        const approvals = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.approval_requested) });
        if (std.mem.eql(u8, mode, "ask")) {
            try std.testing.expectEqual(@as(usize, 1), approvals.count);
            const approval = approvals.items[0].value.approval_requested;
            try std.testing.expectEqualStrings("fetch_page", approval.tool.?.slice());
            try std.testing.expectEqualStrings("docs", approval.server.?.slice());
        } else try std.testing.expectEqual(@as(usize, 0), approvals.count);
        const pending_report = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
        defer std.testing.allocator.free(pending_report);
        try std.testing.expect(std.mem.indexOf(u8, pending_report, "\"tool\":\"fetch_page\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, pending_report, "\"server\":\"docs\"") != null);

        try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
        try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
        if (std.mem.eql(u8, mode, "ask")) {
            try std.testing.expect((try storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true })) == null);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE authorized=0 AND approval_position IS NOT NULL", .{}));
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation", .{}), .decision = .allow_once };
            try allow.key.set("mcp-permission-allow");
            allow.session = session;
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
        }
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE authorized=1", .{}));
        const action = (try storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true })).?;
        try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
        try storage.resolveAction(action, .spawn_failed, "Failed, not run: this Host does not run MCP tool calls yet.", .{});
        try std.testing.expect((try storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true })) == null);
        try std.testing.expect(!storage.isFenced());
        const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try std.testing.expectEqual(binding.turn_id, continuation.turn_id);
        try std.testing.expectEqual(binding.operation_id + 1, continuation.operation_id);
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='spawn_failed' AND attempt_ordinal=0", .{}));
    }
}

test "the ready pick walks the ready index in order and seeks each call without scanning calls" {
    try expectReadyIndex(action_domain.next_ready_action_sql, 3);
}

test "retired tools are found through the ready index without scanning history" {
    try expectReadyIndex(action_domain.retired_action_sql, 2);
}

fn expectReadyIndex(comptime sql: []const u8, parameters: usize) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStoreToolSet(&storage, &tmp, std.testing.io, &mcp_tool_set);
    defer storage.close() catch unreachable;
    const statement = try sqlite.prepare(storage.sqliteDatabase(), "EXPLAIN QUERY PLAN " ++ sql);
    defer _ = c.sqlite3_finalize(statement);
    for (1..parameters + 1) |parameter| try sqlite.bindI64(statement, @intCast(parameter), 1);
    var seeks_call = false;
    var executable_index = false;
    while (true) switch (c.sqlite3_step(statement)) {
        c.SQLITE_ROW => {
            const pointer = c.sqlite3_column_text(statement, 3) orelse return error.InvalidQueryPlan;
            const length = c.sqlite3_column_bytes(statement, 3);
            if (length < 0) return error.InvalidQueryPlan;
            const detail = pointer[0..@intCast(length)];
            seeks_call = seeks_call or std.mem.indexOf(u8, detail, "SEARCH tool_call") != null;
            executable_index = executable_index or std.mem.indexOf(u8, detail, "action_operation_ready") != null;
            try std.testing.expect(std.mem.indexOf(u8, detail, "SCAN tool_call") == null);
            try std.testing.expect(std.mem.indexOf(u8, detail, "SCAN turn") == null);
            try std.testing.expect(std.mem.indexOf(u8, detail, "TEMP B-TREE") == null);
        },
        c.SQLITE_DONE => break,
        else => return error.InvalidQueryPlan,
    };
    try std.testing.expect(seeks_call);
    try std.testing.expect(executable_index);
}

test "MCP invalid and removed calls share their batch rejection lookup rounds" {
    for ([_]bool{ false, true }) |removed| {
        var rounds: [2]u16 = undefined;
        for ([_]usize{ 1, 64 }, &rounds) |count, *cost| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testingStoreToolSet(&storage, &tmp, std.testing.io, &mcp_tool_set);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var command = try completeConfiguration("mcp-rounds-config", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            command.configuration.tools = try .of(&.{ "bash", "fetch_page" });
            const configured = try storage.configure(&command, .{});
            try std.testing.expect(configured == .accepted);
            const session = configured.accepted.session;
            if (removed) {
                var update: wire_request.ConfigureCommand = .{};
                try update.key.set("mcp-rounds-remove");
                update.session = session;
                update.configuration.tools = try .of(&.{"bash"});
                try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            }
            try submitTestMessage(&storage, &tmp, "mcp-rounds-message", "mcp-rounds-message", session.slice(), "fetch");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = try std.testing.allocator.alloc(TestingCall, count);
            defer std.testing.allocator.free(calls);
            const names = try std.testing.allocator.alloc([2][32]u8, count);
            defer std.testing.allocator.free(names);
            for (calls, names, 0..) |*call, *name, index| {
                const id = try std.fmt.bufPrint(&name[1], "call-{d}", .{index});
                call.* = .{
                    .item_id = try std.fmt.bufPrint(&name[0], "item-{d}", .{index}),
                    .name = "fetch_page",
                    .encoded_call_id = id,
                    .decoded_call_id = id,
                    .encoded_arguments = if (removed) "{}" else "{",
                    .decoded_arguments = if (removed) "{}" else "{",
                };
            }
            const before = storage.testing_content_work.rounds;
            try settleCallsForTesting(&storage, &tmp, model, "mcp-rounds-metadata", calls);
            cost.* = storage.testing_content_work.rounds - before;
            try std.testing.expectEqual(@as(u64, count), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE rejection_code=?1", .{if (removed) @as([]const u8, "unknown_tool") else "invalid_arguments"}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(DISTINCT rejection_content_id) FROM model_output_item", .{}));
        }
        try std.testing.expect(rounds[1] <= rounds[0] + 1);
        try std.testing.expect(rounds[1] <= 5);
    }
}

test "MCP permission and core authorization coexist in one Turn" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStoreToolSet(&storage, &tmp, std.testing.io, &mcp_tool_set);
    defer storage.close() catch unreachable;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var command = try completeConfiguration("mixed-core-mcp", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    command.configuration.tools = try .of(&.{ "bash", "fetch_page", "message_agent", "start_agent" });
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("ask");
    const configured = try storage.configure(&command, .{});
    try std.testing.expect(configured == .accepted);
    const session = configured.accepted.session;
    const recipient = try configureTestSession(&storage, "mixed-recipient");
    try submitTestMessage(&storage, &tmp, "recipient-input", "recipient-key", recipient.slice(), "stay busy");
    _ = (try storage.admitNextModelAttempt(.{})).?;
    try submitTestMessage(&storage, &tmp, "mixed-input", "mixed-key", session.slice(), "fetch and delegate");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var decoded_buffer: [96]u8 = undefined;
    const decoded = try std.fmt.bufPrint(&decoded_buffer, "{{\"id\":\"{s}\",\"text\":\"hi\"}}", .{recipient.slice()});
    var encoded_buffer: [128]u8 = undefined;
    const encoded = try std.fmt.bufPrint(&encoded_buffer, "{{\\\"id\\\":\\\"{s}\\\",\\\"text\\\":\\\"hi\\\"}}", .{recipient.slice()});
    const calls = [_]TestingCall{
        .{ .item_id = "mcp-item", .name = "fetch_page", .encoded_call_id = "mcp-call", .decoded_call_id = "mcp-call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "message-item", .name = "message_agent", .encoded_call_id = "message-call", .decoded_call_id = "message-call", .encoded_arguments = encoded, .decoded_arguments = decoded },
        .{ .item_id = "start-item", .name = "start_agent", .encoded_call_id = "start-call", .decoded_call_id = "start-call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    };
    try settleCallsForTesting(&storage, &tmp, model, "mixed-metadata", &calls);
    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE authorized=1", .{}));
    try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
    try std.testing.expect((try storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true })) == null);
    const report = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
    defer std.testing.allocator.free(report);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"tool\":\"fetch_page\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"tool\":\"message_agent\",\"permission_revision\":\"1\",\"authorization\":\"core\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, report, "\"tool\":\"start_agent\",\"permission_revision\":\"1\",\"authorization\":\"core\"") != null);
    try std.testing.expect((try storage.nextCoreWork(.fromFree(1, true))) == null);
    const action_id = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE call_ordinal=0", .{});
    var allow: protocol.PermissionDecisionCommand = .{ .action_id = action_id, .decision = .allow_once };
    try allow.key.set("mixed-allow");
    allow.session = session;
    try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
    const mcp = (try storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true })).?;
    try std.testing.expectEqual(action_id, mcp.action_id);
    try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
    const admission = (try storage.admitActionAttempt(mcp, 30_000, .{})).?;
    try std.testing.expect(admission.ordered);
    try std.testing.expect((try storage.nextCoreWork(.fromFree(1, true))) == null);
    try storage.acknowledgeAction(admission.permit.binding, .{});
    const message = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expect(message.tool == .message_agent);
    try std.testing.expect(try store_testing.sendMessage(&storage, message.binding, recipient.slice(), null));
    const start = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expect(start.tool == .start_agent);
    try std.testing.expect(try storage.failCoreCall(start.binding, "Nothing was started.", .{}));
    try std.testing.expect((try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })) == null);
    try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
    _ = try storage.settleActionAttempt(admission.permit.binding, .succeeded, "done", .{});
    const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqual(model.turn_id, continuation.turn_id);
}

test "MCP work may settle before receipt of a parent stop" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStoreToolSet(&storage, &tmp, std.testing.io, &mcp_tool_set);
    defer storage.close() catch unreachable;
    const parent = try configureTestSession(&storage, "mcp-parent");
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var configuration = try completeConfiguration("mcp-child", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    configuration.configuration.tools = try .of(&.{"fetch_page"});
    configuration.configuration.permission_mode.state = .value;
    try configuration.configuration.permission_mode.value.set("bypass");
    const configured = try storage.configure(&configuration, .{});
    try std.testing.expect(configured == .accepted);
    const child = configured.accepted.session;
    try store_testing.attach(&storage, parent.slice(), child.slice());
    try submitTestMessage(&storage, &tmp, "mcp-child-input", "mcp-child-input", child.slice(), "fetch");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try settleCallsForTesting(&storage, &tmp, model, "mcp-child-calls", &.{
        .{ .item_id = "item", .name = "fetch_page", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    });
    const selected = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.mcp;
    var stop = try completeSessionStop("mcp-parent-stop", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    try storage.resolveAction(selected, .spawn_failed, "before stop delivery", .{});
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NOT NULL", .{}));
    try std.testing.expect((try storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true })) == null);
    try std.testing.expect(try store_testing.deliverChildEnding(&storage, model.turn_id, .{}));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
    try std.testing.expect((try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })) == null);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NOT NULL", .{}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE target_ref=?1 AND kind='stop' AND delivered=1", .{child.slice()}));
    try submitTestMessage(&storage, &tmp, "mcp-child-again", "mcp-child-again", child.slice(), "fetch again");
    const resumed = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try settleCallsForTesting(&storage, &tmp, resumed, "mcp-child-calls-again", &.{
        .{ .item_id = "item-2", .name = "fetch_page", .encoded_call_id = "call-2", .decoded_call_id = "call-2", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    });
    const again = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.mcp;
    try storage.resolveAction(again, .spawn_failed, "interim", .{});
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NOT NULL", .{again.action_id}));
    try std.testing.expect((try storage.admitNextModelAttempt(.{})) != null);
}

const bash_arguments: [2][]const u8 = .{ "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", "{\"description\":\"Run\",\"cmd\":\"true\",\"timeout_ms\":null}" };
const message_arguments: [2][]const u8 = .{ "{\\\"id\\\":\\\"zzzzzz\\\",\\\"text\\\":\\\"hi\\\"}", "{\"id\":\"zzzzzz\",\"text\":\"hi\"}" };
const stop_arguments: [2][]const u8 = .{ "{\\\"action\\\":\\\"1\\\"}", "{\"action\":\"1\"}" };

fn queueCalls(storage: *Store, tmp: *std.testing.TmpDir, allocator: std.mem.Allocator, names: []const []const u8) !void {
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var configuration = try completeConfiguration("ready-calls", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    configuration.configuration.tools = try .of(&.{ "bash", "fetch_page", "message_agent", "stop_action" });
    configuration.configuration.permission_mode.state = .value;
    try configuration.configuration.permission_mode.value.set("bypass");
    const configured = try storage.configure(&configuration, .{});
    try std.testing.expect(configured == .accepted);
    try submitTestMessage(storage, tmp, "ready-calls-input", "ready-calls-input", configured.accepted.session.slice(), "propose");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = try allocator.alloc(TestingCall, names.len);
    for (calls, names, 0..) |*call, name, index| {
        const id = try allocator.print("call-{d}", .{index});
        const arguments: [2][]const u8 = if (std.mem.eql(u8, name, "bash")) bash_arguments else if (std.mem.eql(u8, name, "message_agent")) message_arguments else if (std.mem.eql(u8, name, "stop_action")) stop_arguments else .{ "{}", "{}" };
        call.* = .{ .item_id = id, .name = name, .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = arguments[0], .decoded_arguments = arguments[1] };
    }
    try settleCallsForTesting(storage, tmp, model, "ready-calls", calls);
    try std.testing.expectEqual(names.len, try store_testing.sqlite_only.queryU64(storage, "SELECT count(*) FROM action_operation WHERE authorized=1 AND resolution_code IS NULL AND attempt_ordinal=0", .{}));
}

test "the ready pick costs the same with one or a thousand queued calls when every runner is open" {
    var costs: [2]c_int = undefined;
    for ([_]usize{ 1, 1000 }, &costs) |count, *cost| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStoreToolSet(&storage, &tmp, std.testing.io, &mcp_tool_set);
        defer storage.close() catch unreachable;
        const names = try allocator.alloc([]const u8, count);
        for (names, 0..) |*name, index| name.* = switch (index % 3) {
            0 => "fetch_page",
            1 => "bash",
            else => "message_agent",
        };
        try queueCalls(&storage, &tmp, allocator, names);
        const first = try store_testing.sqlite_only.queryU64(&storage, "SELECT min(action_id) FROM action_operation", .{});
        const statement = try sqlite.prepare(storage.sqliteDatabase(), action_domain.next_ready_action_sql);
        defer _ = c.sqlite3_finalize(statement);
        for (1..4) |parameter| try sqlite.bindI64(statement, @intCast(parameter), 1);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(statement));
        try std.testing.expectEqual(first, @as(u64, @intCast(c.sqlite3_column_int64(statement, 0))));
        try std.testing.expectEqual(c.SQLITE_DONE, c.sqlite3_step(statement));
        cost.* = c.sqlite3_stmt_status(statement, c.SQLITE_STMTSTATUS_VM_STEP, 0);
    }
    try std.testing.expectEqual(costs[0], costs[1]);
}

test "the ready pick takes the oldest ready call of any kind and skips only runners that are not ready" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStoreToolSet(&storage, &tmp, std.testing.io, &mcp_tool_set);
    defer storage.close() catch unreachable;
    try queueCalls(&storage, &tmp, arena.allocator(), &.{ "bash", "fetch_page", "message_agent" });
    const ids: [3]u64 = .{
        try store_testing.sqlite_only.queryU64(&storage, "SELECT min(action_id) FROM action_operation", .{}),
        try store_testing.sqlite_only.queryU64(&storage, "SELECT min(action_id)+1 FROM action_operation", .{}),
        try store_testing.sqlite_only.queryU64(&storage, "SELECT max(action_id) FROM action_operation", .{}),
    };
    const open: DispatchCapacity = .{ .free_credit = .one, .mcp_open = true };
    const bash_busy: DispatchCapacity = .{ .free_credit = .one, .mcp_open = true, .bash_open = false };
    const both_busy: DispatchCapacity = .{ .free_credit = .one, .mcp_open = false, .bash_open = false };

    try std.testing.expect(try storage.nextCoreWork(open) == null);
    try std.testing.expect(try storage.nextAction(.mcp, open) == null);
    try std.testing.expectEqual(ids[0], (try storage.nextAction(.bash, open)).?.action_id);
    try std.testing.expectEqual(ids[1], (try storage.nextCoreWork(bash_busy)).?.mcp.action_id);
    try std.testing.expectEqual(ids[2], (try storage.nextCoreWork(both_busy)).?.action.binding.action_id);
    try std.testing.expect(try storage.nextCoreWork(.{ .free_credit = .none, .mcp_open = true }) == null);

    try std.testing.expectEqual(ids[0], (try storage.admitNextActionAttempt(open, 300_000, .{})).?.permit.binding.action_id);
    const mcp = (try storage.nextCoreWork(open)).?.mcp;
    try std.testing.expectEqual(ids[1], mcp.action_id);
    try storage.resolveAction(mcp, .spawn_failed, "not run", .{});
    try std.testing.expectEqual(ids[2], (try storage.nextCoreWork(open)).?.action.binding.action_id);
}

test "every call, stop_action included, waits for a free execution slot" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStoreToolSet(&storage, &tmp, std.testing.io, &mcp_tool_set);
    defer storage.close() catch unreachable;
    try queueCalls(&storage, &tmp, arena.allocator(), &.{ "message_agent", "stop_action" });
    for ([_]bool{ false, true }) |mcp_open| {
        try std.testing.expect(try storage.nextCoreWork(.fromFree(0, mcp_open)) == null);
        try std.testing.expect(!(try storage.dispatchWork(false, .fromFree(0, mcp_open))).core);
    }
    const message = (try storage.nextCoreWork(.fromFree(1, false))).?.action;
    try std.testing.expectEqual(action_domain.CoreTool.message_agent, message.tool);
}

fn queueParallelCalls(storage: *Store, tmp: *std.testing.TmpDir, comptime key: []const u8, count: usize) !protocol.Bounded(protocol.max_session_bytes) {
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var command = try completeConfiguration(key, "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    command.configuration.tools = try .of(&.{ "fetch_page", "message_agent" });
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("bypass");
    const session = (try storage.configure(&command, .{})).accepted.session;
    try submitTestMessage(storage, tmp, key, key ++ "-message", session.slice(), "fetch");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = [_]TestingCall{
        .{ .item_id = "one", .name = "fetch_page", .encoded_call_id = "one", .decoded_call_id = "one", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "two", .name = "fetch_page", .encoded_call_id = "two", .decoded_call_id = "two", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "core", .name = "message_agent", .encoded_call_id = "core", .decoded_call_id = "core", .encoded_arguments = "{\\\"id\\\":\\\"zzzzzz\\\",\\\"text\\\":\\\"hi\\\"}", .decoded_arguments = "{\"id\":\"zzzzzz\",\"text\":\"hi\"}" },
    };
    try settleCallsForTesting(storage, tmp, model, key ++ "-calls", calls[0..count]);
    return session;
}

test "MCP calls in one Session run at once and recover without replay" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStoreToolSet(&storage, &tmp, std.testing.io, &mcp_tool_set);
    defer storage.close() catch unreachable;
    const session = try queueParallelCalls(&storage, &tmp, "mcp-parallel-a", 3);
    var replacement_records = mcp_records;
    for (&replacement_records) |*record| {
        if (!std.mem.eql(u8, record.name, "fetch_page")) continue;
        record.server = "replacement";
        record.input_schema = "{}";
    }
    var replacement_digests: [mcp_records.len][32]u8 = undefined;
    for (&replacement_records, &replacement_digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
    const replacement_tool_set: tool_defs.HostToolSet = .{ .records = &replacement_records, .digests = &replacement_digests };
    try opening.saveHostToolSet(&storage, &replacement_tool_set);
    const first_call = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.mcp;
    const first = first_call.action_id;
    try std.testing.expectEqual(first, (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.mcp.action_id);
    const binding = (try storage.admitActionAttempt(first_call, 1234, .{})).?.permit.binding;
    const core = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    try std.testing.expectEqual(first + 2, core.binding.action_id);
    try std.testing.expect(try storage.failCoreCall(core.binding, "Invalid arguments: missing target.", .{}));
    const first_next = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.mcp;
    try std.testing.expectEqual(first + 1, first_next.action_id);
    _ = (try storage.admitActionAttempt(first_next, 1234, .{})).?.permit.binding;
    var input: action_domain.ActionExecutionInput = undefined;
    try storage.readActionExecutionInput(.mcp, binding, &input);
    try std.testing.expectEqualStrings(session.slice(), input.session.slice());
    try std.testing.expectEqualStrings(input.session.slice(), input.runner.mcp.root.slice());
    try std.testing.expect(input.runner.mcp.parent == null);
    try std.testing.expectEqualStrings("fetch_page", input.runner.mcp.name.slice());
    try std.testing.expectEqual(@as(u64, 1234), input.timeout_ms);
    try std.testing.expectEqual(@as(usize, 32), input.sender_handle.slice().len);
    try std.testing.expectEqualStrings("docs", input.runner.mcp.server.slice());
    try std.testing.expectEqual(@as(u64, mcp_record.input_schema.len), input.runner.mcp.input_schema.?.length);
    try std.testing.expectEqualSlices(u8, &protocol.contentDigest(mcp_record.input_schema), &input.runner.mcp.input_schema.?.digest);
    try std.testing.expect(try storage.recoverOneUncertainAction(action_domain.ActiveOperationFilter.empty()));
    try std.testing.expect(try storage.recoverOneUncertainAction(action_domain.ActiveOperationFilter.empty()));
    for ([_]u64{ first, first + 1 }) |recovered| {
        try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation action JOIN content c ON c.content_id=action.resolution_content_id WHERE action.action_id=?1 AND action.attempt_ordinal=1 AND action.resolution_code='indeterminate' AND CAST(c.payload AS TEXT) LIKE ?2", .{ recovered, "%Host stopped%" }));
    }
    const other_session = try queueParallelCalls(&storage, &tmp, "mcp-parallel-b", 2);
    const other_call = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.mcp;
    const other = other_call.action_id;
    try std.testing.expect(other > first + 2);
    const unsent = (try storage.admitActionAttempt(other_call, 600_000, .{})).?.permit.binding;
    const other_next = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.mcp;
    try std.testing.expectEqual(other + 1, other_next.action_id);
    const sent = (try storage.admitActionAttempt(other_next, 5_000, .{})).?.permit.binding;
    var stop = try completeSessionStop("mcp-parallel-stop", other_session.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    _ = try storage.settleActionAttempt(unsent, .spawn_failed, "not available", .{});
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation action JOIN content c ON c.content_id=action.resolution_content_id WHERE action.action_id=?1 AND action.resolution_code='spawn_failed' AND CAST(c.payload AS TEXT) LIKE ?2", .{ unsent.action_id, "%not available%" }));
    _ = try storage.settleActionAttempt(sent, .succeeded, "terminal result raced stop", .{});
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation action JOIN content c ON c.content_id=action.resolution_content_id WHERE action.action_id=?1 AND action.resolution_code='succeeded' AND CAST(c.payload AS TEXT) LIKE ?2", .{ sent.action_id, "%terminal result raced stop%" }));
}

test "a call handed to a server task is backgrounded, skipped by recovery and settled once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStoreToolSet(&storage, &tmp, std.testing.io, &mcp_tool_set);
    defer storage.close() catch unreachable;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var command = try completeConfiguration("mcp-task", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    command.configuration.tools = try .of(&.{"fetch_page"});
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("bypass");
    const session = (try storage.configure(&command, .{})).accepted.session;
    try submitTestMessage(&storage, &tmp, "mcp-task", "mcp-task-message", session.slice(), "fetch");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = [_]TestingCall{
        .{ .item_id = "held", .name = "fetch_page", .encoded_call_id = "held", .decoded_call_id = "held", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "local", .name = "fetch_page", .encoded_call_id = "local", .decoded_call_id = "local", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        .{ .item_id = "stopped", .name = "fetch_page", .encoded_call_id = "stopped", .decoded_call_id = "stopped", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    };
    try settleCallsForTesting(&storage, &tmp, model, "mcp-task-calls", &calls);
    const capacity: DispatchCapacity = .{ .free_credit = .one, .mcp_open = true };
    const held = (try storage.admitActionAttempt((try storage.nextCoreWork(capacity)).?.mcp, 1000, .{})).?.permit.binding;
    const local = (try storage.admitActionAttempt((try storage.nextCoreWork(capacity)).?.mcp, 1000, .{})).?.permit.binding;

    const handle: action_task.Handle = .{ .server = "docs", .task_id = "t\\u002d1", .ttl_ms = 1_800_000, .poll_interval_ms = null };
    const longest: [action_task.max_task_id_bytes + 1]u8 = @splat('t');
    for ([_]action_task.Handle{
        .{ .server = "docs", .task_id = "", .ttl_ms = null, .poll_interval_ms = null },
        .{ .server = "docs", .task_id = &longest, .ttl_ms = null, .poll_interval_ms = null },
        .{ .server = "", .task_id = "t", .ttl_ms = null, .poll_interval_ms = null },
    }) |invalid| try std.testing.expectError(error.InvalidActionTask, storage.handActionToServer(local, invalid, .{}));
    const handed_at = try storage.handActionToServer(held, handle, .{});
    try std.testing.expectError(error.StaleActionAttemptBinding, storage.handActionToServer(held, handle, .{}));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND background_position IS NOT NULL AND resolution_code IS NULL", .{held.action_id}));

    try std.testing.expect(try storage.recoverOneUncertainAction(action_domain.ActiveOperationFilter.empty()));
    try std.testing.expect(!try storage.recoverOneUncertainAction(action_domain.ActiveOperationFilter.empty()));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='indeterminate'", .{local.action_id}));

    var open: [2]action_task.Open = undefined;
    try std.testing.expectEqual(@as(usize, 1), try storage.readServerTasks(0, &open));
    try std.testing.expectEqualDeep(held, open[0].binding);
    try std.testing.expectEqualStrings("docs", open[0].server.slice());
    try std.testing.expectEqualStrings("t\\u002d1", open[0].task_id.slice());
    try std.testing.expectEqual(@as(?u64, 1_800_000), open[0].ttl_ms);
    try std.testing.expectEqual(@as(?u64, null), open[0].poll_interval_ms);
    try std.testing.expect(open[0].handed_at > 0);
    try std.testing.expectEqual(open[0].handed_at, handed_at);
    try std.testing.expectEqual(@as(usize, 0), try storage.readServerTasks(held.action_id, &open));

    _ = try storage.settleActionAttempt(open[0].binding, .succeeded, "42 rows", .{});
    try std.testing.expectEqual(@as(usize, 0), try storage.readServerTasks(0, &open));

    const stopped = (try storage.admitActionAttempt((try storage.nextCoreWork(capacity)).?.mcp, 1000, .{})).?.permit.binding;
    var stop = try completeSessionStop("mcp-task-stop", session.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    try std.testing.expectError(error.SupersededByControl, storage.handActionToServer(stopped, handle, .{}));
    try std.testing.expectEqual(@as(usize, 0), try storage.readServerTasks(0, &open));
}

test "a gone parent ends the MCP root walk at the last reference" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStoreToolSet(&storage, &tmp, std.testing.io, &mcp_tool_set);
    defer storage.close() catch unreachable;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);

    var parent_command = try completeConfiguration("mcp-gone-parent", "", workspace, "model-a");
    parent_command.configuration.tools = try .of(&.{ "bash", "fetch_page" });
    const parent_reply = try storage.configure(&parent_command, .{});
    try std.testing.expect(parent_reply == .accepted);
    const parent = parent_reply.accepted.session.slice();

    var child_command: wire_request.ConfigureCommand = .{};
    try child_command.key.set("mcp-gone-child");
    child_command.configuration = try tests.testingAgentSpec(&.{ "bash", "fetch_page" }, "bypass");
    child_command.configuration.parent.state = .value;
    try child_command.configuration.parent.value.set(parent);
    const child_reply = try storage.configure(&child_command, .{});
    try std.testing.expect(child_reply == .accepted);
    const session = child_reply.accepted.session;
    try submitTestMessage(&storage, &tmp, "mcp-gone-message", "mcp-gone-message", session.slice(), "fetch");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = [_]TestingCall{
        .{ .item_id = "item-1", .name = "fetch_page", .encoded_call_id = "call-1", .decoded_call_id = "call-1", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    };
    try settleCallsForTesting(&storage, &tmp, binding, "mcp-gone-metadata", &calls);
    const ready = (try storage.nextAction(.mcp, .{ .free_credit = .one, .mcp_open = true })).?;
    const action_binding = (try storage.admitActionAttempt(ready, 300_000, .{})).?.permit.binding;

    try store_testing.sqlite_only.exec(&storage, "PRAGMA foreign_keys=OFF", .{});
    try store_testing.sqlite_only.exec(&storage, "DELETE FROM session WHERE session_ref=?1", .{parent});
    try store_testing.sqlite_only.exec(&storage, "PRAGMA foreign_keys=ON", .{});

    var input: action_domain.ActionExecutionInput = undefined;
    try storage.readActionExecutionInput(.mcp, action_binding, &input);
    try std.testing.expectEqualStrings(parent, input.runner.mcp.parent.?.slice());
    try std.testing.expectEqualStrings(parent, input.runner.mcp.root.slice());
    try std.testing.expect(!storage.isFenced());
}
