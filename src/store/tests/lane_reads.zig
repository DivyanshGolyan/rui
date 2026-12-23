const std = @import("std");
const protocol = @import("../../protocol.zig");
const tool_defs = @import("../../tools.zig");
const change_ring = @import("../../change_ring.zig");
const store_slice = @import("../../store_slice.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const action_domain = @import("../domain/action.zig");
const action_task = @import("../domain/action_task.zig");
const store_testing = @import("../testing.zig");
const shared_fixtures = @import("../tests.zig");
const DispatchCapacity = action_domain.Capacity;
const Session = protocol.Bounded(protocol.max_session_bytes);
const TestingCall = shared_fixtures.TestingCall;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const submitTestMessage = store_testing.submitTestMessage;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;

const app_tools = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}}]";
const mcp_records = shared_fixtures.testingHostToolRecords(&.{
    .{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a docs page.", .input_schema = "{\"type\":\"object\"}" },
});
const mcp_digests = blk: {
    @setEvalBranchQuota(1_000_000);
    var out: [mcp_records.len][32]u8 = undefined;
    for (&mcp_records, &out) |*record, *digest| digest.* = tool_defs.recordDigest(record);
    break :blk out;
};
const mcp_tool_set: tool_defs.HostToolSet = .{ .records = &mcp_records, .digests = &mcp_digests };

fn openLanes(case: *const store_testing.Case, storage: *Store, tmp: *std.testing.TmpDir, host_tool_set: *const tool_defs.HostToolSet) !void {
    return store_testing.testingStoreWith(case, storage, tmp, std.testing.io, .{
        .lanes = switch (case.engine) {
            .mysql => store_core.compiled_lanes,
            .sqlite => 1,
        },
        .host_tool_set = host_tool_set,
    });
}

fn sessionHomedOn(storage: *Store, home: u8, prefix: []const u8, app: bool) !Session {
    const count: u8 = @intCast(storage.lanes().len);
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var key: [64]u8 = undefined;
    for (0..store_testing.homeDraws(count)) |index| {
        var command = try completeConfiguration(try std.fmt.bufPrint(&key, "{s}-{d}", .{ prefix, index }), "", workspace, "model-a");
        if (app) {
            command.configuration.tools = .{};
            command.configuration.app_tools = .{ .state = .value, .borrowed = app_tools.ptr, .length = app_tools.len, .digest = protocol.contentDigest(app_tools) };
        } else {
            command.configuration.tools = try .of(&.{"fetch_page"});
        }
        command.configuration.permission_mode.state = .value;
        try command.configuration.permission_mode.value.set("bypass");
        const reply = try storage.configure(&command, .{});
        try std.testing.expect(reply == .accepted);
        const session = reply.accepted.session;
        const id: change_ring.Id = session.slice()[0..change_ring.id_bytes].*;
        if (store_slice.home(&id, count) == home) return session;
    }
    return error.TestUnexpectedResult;
}

fn expectOneServerTask(storage: *Store, binding: action_domain.ActionAttemptBinding, task_id: []const u8) !void {
    var open: [2]action_task.Open = undefined;
    try std.testing.expectEqual(@as(usize, 1), try storage.readServerTasks(0, &open));
    try std.testing.expectEqualDeep(binding, open[0].binding);
    try std.testing.expectEqualStrings(task_id, open[0].task_id.slice());
}

fn startAppTurn(storage: *Store, tmp: *std.testing.TmpDir, session: Session) !store_core.AttemptBinding {
    try submitTestMessage(storage, tmp, "lane-read-app-input", "lane-read-app-message", session.slice(), "ask the app");
    return (try storage.admitNextModelAttempt(.{})).?.permit.binding;
}

fn settleAppCalls(storage: *Store, tmp: *std.testing.TmpDir, model: store_core.AttemptBinding) !void {
    try settleCallsForTesting(storage, tmp, model, "lane-read-app-calls", &.{
        .{ .item_id = "lane-read-app-item", .name = "ask", .encoded_call_id = "lane-read-app-call", .decoded_call_id = "lane-read-app-call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    });
}

fn appCallDue(storage: *Store) !u64 {
    return (try storage.nextAppCallDue()) orelse error.TestUnexpectedResult;
}

fn startServerTask(storage: *Store, tmp: *std.testing.TmpDir, home: u8, comptime key: []const u8) !action_domain.ActionAttemptBinding {
    const session = try sessionHomedOn(storage, home, key, false);
    try submitTestMessage(storage, tmp, key ++ "-input", key ++ "-message", session.slice(), "fetch");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try settleCallsForTesting(storage, tmp, model, key ++ "-calls", &.{
        .{ .item_id = "lane-read-task-item", .name = "fetch_page", .encoded_call_id = "lane-read-task-call", .decoded_call_id = "lane-read-task-call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    });
    const capacity: DispatchCapacity = .{ .free_credit = .one, .mcp_open = true };
    return (try storage.admitActionAttempt((try storage.nextCoreWork(capacity)).?.mcp, 1000, .{})).?.permit.binding;
}

test "opening skips missing Session state when restoring server tasks" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLanes(case, &storage, &tmp, &mcp_tool_set);
            const missing = try startServerTask(&storage, &tmp, 0, "missing");
            const healthy = try startServerTask(&storage, &tmp, 0, "healthy");
            for ([_]action_domain.ActionAttemptBinding{ missing, healthy }) |binding| {
                try storage.handActionToServer(binding, .{ .server = "docs", .task_id = &binding.session, .ttl_ms = null, .poll_interval_ms = null }, .{});
            }
            try store_testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{&missing.session});
            try storage.close();
            try openLanes(case, &storage, &tmp, &mcp_tool_set);
            defer storage.close() catch unreachable;
            try expectOneServerTask(&storage, healthy, &healthy.session);
        }
    }.run);
}

test "a stop posted to a Store lane answers SessionDamaged for a damaged Session" {
    try store_testing.forEachEngine(struct {
        const Client = struct {
            storage: *Store,
            session: Session,
            damaged: bool = false,
            done: std.atomic.Value(bool) = .init(false),

            fn run(client: *@This()) void {
                var command: @import("../../command_input.zig").SessionStopCommand = .{ .session = client.session };
                command.key.set("damaged-lane-stop") catch unreachable;
                const reply = client.storage.stopSession(&command, .{});
                client.damaged = reply == .session_damaged;
                client.done.store(true, .release);
            }
        };

        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLanes(case, &storage, &tmp, &mcp_tool_set);
            defer storage.close() catch unreachable;
            if (storage.lanes().len < 2) return;
            const session = try sessionHomedOn(&storage, 1, "damaged-stop", false);
            try store_testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{session.slice()});
            var unit: @import("../lane_unit.zig").Unit = .{ .lane = &storage.lanes()[1] };
            var wake: @import("../../DispatchWake.zig") = .{};
            unit.attach(wake.sender());
            defer unit.detach();
            defer unit.stop();
            var client: Client = .{ .storage = &storage, .session = session };
            const thread = try std.Thread.spawn(.{}, Client.run, .{&client});
            defer thread.join();
            while (!client.done.load(.acquire)) {
                _ = unit.receive();
                while (!unit.idle()) if (!unit.advance()) unit.awaitForTesting();
            }
            try std.testing.expect(client.damaged);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "readServerTasks returns a task handed on lane 1 inside an open group and after commit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLanes(case, &storage, &tmp, &mcp_tool_set);
            defer storage.close() catch unreachable;
            if (storage.lanes().len < 2) return;
            const held = try startServerTask(&storage, &tmp, 1, "lane-read-task");
            const handle: action_task.Handle = .{ .server = "docs", .task_id = "lane-read-task-1", .ttl_ms = 1_800_000, .poll_interval_ms = null };
            {
                const deferral = storage.queue().deferOnThisThread();
                defer deferral.end();
                try storage.handActionToServer(held, handle, .{});
                try expectOneServerTask(&storage, held, "lane-read-task-1");
                try storage.closeGroup();
            }
            try expectOneServerTask(&storage, held, "lane-read-task-1");
        }
    }.run);
}

test "heldAppCall returns a claim made on lane 1 inside an open group and after commit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLanes(case, &storage, &tmp, &tool_defs.built_in_tool_set);
            defer storage.close() catch unreachable;
            if (storage.lanes().len < 2) return;
            const session = try sessionHomedOn(&storage, 1, "lane-read-held", true);
            const model = try startAppTurn(&storage, &tmp, session);
            try settleAppCalls(&storage, &tmp, model);
            const due = try appCallDue(&storage);
            const handle = storage.appClaimant(1).handle(1);
            const served = [_][32]u8{tool_defs.recordDigest(&.{ .name = "ask", .owner = .app, .description = "Ask.", .input_schema = "{\"type\":\"object\"}" })};
            {
                const deferral = storage.queue().deferOnThisThread();
                defer deferral.end();
                try std.testing.expect((try storage.claimAppCall(session.slice(), &served, &handle, due - 1, .{})) != null);
                try std.testing.expect((try storage.heldAppCall(&handle)) != null);
                try storage.closeGroup();
            }
            try std.testing.expect((try storage.heldAppCall(&handle)) != null);
        }
    }.run);
}

test "nextAppCallDue sees an app call settled on lane 1 inside an open group and after commit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLanes(case, &storage, &tmp, &tool_defs.built_in_tool_set);
            defer storage.close() catch unreachable;
            if (storage.lanes().len < 2) return;
            const session = try sessionHomedOn(&storage, 1, "lane-read-due", true);
            const model = try startAppTurn(&storage, &tmp, session);
            var inside: u64 = undefined;
            {
                const deferral = storage.queue().deferOnThisThread();
                defer deferral.end();
                try settleAppCalls(&storage, &tmp, model);
                inside = try appCallDue(&storage);
                try storage.closeGroup();
            }
            try std.testing.expectEqual(inside, try appCallDue(&storage));
        }
    }.run);
}
