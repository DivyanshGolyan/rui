const std = @import("std");
const testing_live = @import("../testing_live.zig");
const protocol = @import("../../protocol.zig");
const tool_defs = @import("../../tools.zig");
const change_ring = @import("../../change_ring.zig");
const store_slice = @import("../../store_slice.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const action_domain = @import("../domain/action.zig");
const action_task = @import("../domain/action_task.zig");
const store_testing = @import("../testing.zig");
const unit_calls = @import("../testing_live.zig");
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

fn damageAppCall(storage: *Store, action: u64) !void {
    try store_testing.exec(storage, "UPDATE content SET private=1 WHERE content_id=(SELECT content_id FROM action_value WHERE action_id=?1)", .{action});
    try store_testing.withoutForeignKeys(storage, "DELETE FROM model_output_item WHERE operation_id=(SELECT parent_operation_id FROM action_operation WHERE action_id=?1)", .{action});
}

fn appCallDue(storage: *Store) !u64 {
    return (try unit_calls.nextAppCallDue(storage)) orelse error.TestUnexpectedResult;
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

test "only a handed-off MCP task keeps readable input after reopening clears senders" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var input: action_domain.ActionExecutionInput = undefined;
            const held, const local = blk: {
                try openLanes(case, &storage, &tmp, &mcp_tool_set);
                defer storage.close() catch unreachable;
                const held = try startServerTask(&storage, &tmp, 0, "held");
                const local = try startServerTask(&storage, &tmp, 0, "local");
                _ = try storage.handActionToServer(held, .{ .server = "docs", .task_id = "task", .ttl_ms = null, .poll_interval_ms = null }, .{});
                try storage.readActionExecutionInput(.mcp, held, &input);
                try std.testing.expectEqual(32, input.sender_handle.slice().len);
                break :blk .{ held, local };
            };
            try openLanes(case, &storage, &tmp, &mcp_tool_set);
            defer storage.close() catch unreachable;
            try storage.readActionExecutionInput(.mcp, held, &input);
            try std.testing.expectEqualStrings("", input.sender_handle.slice());
            try std.testing.expectEqualStrings("fetch_page", input.runner.mcp.name.slice());
            try std.testing.expectEqualStrings("docs", input.runner.mcp.server.slice());
            try std.testing.expectError(error.StaleActionAttemptBinding, storage.readActionExecutionInput(.mcp, local, &input));
        }
    }.run);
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
                _ = try storage.handActionToServer(binding, .{ .server = "docs", .task_id = &binding.session, .ttl_ms = null, .poll_interval_ms = null }, .{});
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
                _ = unit.receive(false);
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
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLanes(case, &storage, &tmp, &mcp_tool_set);
            defer storage.close() catch unreachable;
            if (storage.lanes().len < 2) return;
            const held = try startServerTask(&storage, &tmp, 1, "lane-read-task");
            const handle: action_task.Handle = .{ .server = "docs", .task_id = "lane-read-task-1", .ttl_ms = 1_800_000, .poll_interval_ms = null };
            {
                const deferral = storage.queue().groupForTesting();
                defer deferral.end();
                _ = try storage.handActionToServer(held, handle, .{});
                try expectOneServerTask(&storage, held, "lane-read-task-1");
                try storage.settle();
            }
            try expectOneServerTask(&storage, held, "lane-read-task-1");
        }
    }.run);
}

test "client app loans claim across homes, replay publication and settle only once" {
    try store_testing.forEachEngine(struct {
        const Request = @import("../client_request.zig");
        const Unit = @import("../lane_unit.zig").Unit;

        fn notify(_: *anyopaque) void {}

        fn receive(request: *Request, units: []Unit) !Request.Result {
            while (true) {
                for (units) |*unit| {
                    if (!unit.receive(false)) continue;
                    while (!unit.advance()) {
                        try std.testing.expect(request.state() == .waiting);
                        unit.awaitForTesting();
                    }
                    unit.settleForTesting();
                    break;
                } else return error.TestUnexpectedResult;
                try std.testing.expect(request.state() == .returned);
                const result = try request.collect();
                if (result != .redirected) return result;
            }
        }

        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |damaged| try exchange(case, damaged);
        }

        fn exchange(case: *store_testing.Case, damaged: bool) !void {
            if (case.engine != .mysql) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLanes(case, &storage, &tmp, &tool_defs.built_in_tool_set);
            defer storage.close() catch unreachable;
            const session = try sessionHomedOn(&storage, if (storage.lanes().len > 1) 1 else 0, "client-app", true);
            try settleAppCalls(&storage, &tmp, try startAppTurn(&storage, &tmp, session));
            const due = try appCallDue(&storage);
            const handle = storage.appClaimant(1).handle(1);
            const served = [_][32]u8{tool_defs.recordDigest(&.{ .name = "ask", .owner = .app, .description = "Ask.", .input_schema = "{\"type\":\"object\"}" })};
            var wake = try @import("../../DispatchWake.zig").init();
            defer wake.deinit();
            const units = try std.testing.allocator.alloc(Unit, storage.lanes().len);
            defer std.testing.allocator.free(units);
            for (storage.lanes(), units) |*lane, *unit| {
                unit.* = .{ .lane = lane };
                unit.attach(wake.sender());
            }
            defer for (units) |*unit| {
                unit.stop();
                unit.detach();
            };
            var request: Request = .{ .store = &storage, .fixture = true, .memory = .init(std.testing.allocator), .wake = .{ .context = &wake, .notify = notify } };
            defer request.deinit();
            try request.submit(.{ .claim = .{ .input = .{ .lane = session.slice(), .served = &served, .handle = &handle, .clock = .{ .at = due - 1 } }, .faults = .{} } });
            const call = (try receive(&request, units)).app_claim orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(session.slice(), &call.binding.session);
            var background: @import("../../command_input.zig").ActionBackgroundCommand = .{ .action_id = call.binding.action_id };
            try background.key.set("client-background");
            try background.session.set(session.slice());
            try request.write(.action_background, &background, {}, .{});
            try std.testing.expect((try receive(&request, units)).action_background == .accepted);
            for ([_]bool{ false, true }) |replayed| {
                try request.submit(.{ .publish = .{ .handle = &handle, .key = "value-key", .bytes = "value" } });
                const published = (try receive(&request, units)).action_publish;
                try std.testing.expect(published == .accepted and published.accepted.replayed == replayed);
            }
            try request.submit(.{ .held = &handle });
            try std.testing.expectEqualDeep(call.binding, (try receive(&request, units)).held_call.?.binding);
            if (damaged) {
                try damageAppCall(&storage, call.binding.action_id);
                try request.submit(.{ .publish = .{ .handle = &handle, .key = "value-key", .bytes = "value" } });
                try std.testing.expectError(error.SessionDamaged, receive(&request, units));
                try request.submit(.{ .held = &handle });
                try std.testing.expectError(error.SessionDamaged, receive(&request, units));
                return std.testing.expect(!storage.isFenced());
            }
            try request.submit(.{ .settle = .{ .binding = call.binding, .code = .succeeded, .result = .{ .value = .{ .text = "answer" }, .claimant = &handle, .evidence = .{ .primary = .{ .effect = .answered } } }, .faults = .{} } });
            try std.testing.expect((try receive(&request, units)) == .app_settle);
            try request.submit(.{ .held = &handle });
            try std.testing.expect((try receive(&request, units)).held_call == null);
            var stop: @import("../../command_input.zig").ActionStopCommand = .{ .action_id = call.binding.action_id };
            try stop.key.set("client-action-stop");
            try stop.session.set(session.slice());
            try request.write(.action_stop, &stop, {}, .{});
            const stopped = (try receive(&request, units)).action_stop;
            try std.testing.expect(stopped == .accepted and stopped.accepted.resolution != null);
        }
    }.run);
}

test "a client app claim waits its chat's turn and reads the time when it scans" {
    try store_testing.forEachEngine(struct {
        const Request = @import("../client_request.zig");
        const Unit = @import("../lane_unit.zig").Unit;
        const commands = @import("../../command_input.zig");

        var clock_ms: u64 = 0;

        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .{ .nanoseconds = @as(i96, clock_ms) * std.time.ns_per_ms };
        }

        fn notify(_: *anyopaque) void {}

        fn step(unit: *Unit) bool {
            if (!unit.receive(false)) return false;
            unit.settleForTesting();
            return true;
        }

        fn finish(request: *Request, units: []Unit) !Request.Result {
            while (true) {
                while (request.state() == .waiting) {
                    var moved = false;
                    for (units) |*unit| moved = step(unit) or moved;
                    if (!moved) return error.TestUnexpectedResult;
                }
                const result = try request.collect();
                if (result != .redirected) return result;
            }
        }

        fn run(case: *store_testing.Case) !void {
            if (case.engine != .mysql) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLanes(case, &storage, &tmp, &tool_defs.built_in_tool_set);
            defer storage.close() catch unreachable;
            const session = try sessionHomedOn(&storage, 0, "ordered-claim", true);
            const last = storage.lanes().len - 1;
            const other = try sessionHomedOn(&storage, @intCast(last), "ordered-claim-other", true);
            try settleAppCalls(&storage, &tmp, try startAppTurn(&storage, &tmp, session));
            const due = try appCallDue(&storage);
            var vtable = std.testing.io.vtable.*;
            vtable.now = now;
            const clock: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
            const handle = storage.appClaimant(1).handle(1);
            const served = [_][32]u8{tool_defs.recordDigest(&.{ .name = "ask", .owner = .app, .description = "Ask.", .input_schema = "{\"type\":\"object\"}" })};
            var wake = try @import("../../DispatchWake.zig").init();
            defer wake.deinit();
            const units = try std.testing.allocator.alloc(Unit, storage.lanes().len);
            defer std.testing.allocator.free(units);
            for (storage.lanes(), units) |*lane, *unit| {
                unit.* = .{ .lane = lane };
                unit.attach(wake.sender());
            }
            defer for (units) |*unit| {
                unit.stop();
                unit.detach();
            };
            var request: Request = .{ .store = &storage, .fixture = true, .memory = .init(std.testing.allocator), .wake = .{ .context = &wake, .notify = notify } };
            defer request.deinit();
            const claiming = &request;
            const claim: Request.Action = .{ .claim = .{ .input = .{ .lane = session.slice(), .served = &served, .handle = &handle, .clock = .{ .real = clock } }, .faults = .{} } };

            clock_ms = due - 1;
            try claiming.submit(claim);
            try std.testing.expect(step(&units[0]));
            try std.testing.expect(try claiming.collect() == .redirected);
            clock_ms = due;
            try std.testing.expect((try finish(claiming, units)).app_claim == null);

            if (storage.lanes().len < 2) return;
            clock_ms = due - 1;
            var stops: [3]commands.SessionStopCommand = @splat(.{});
            for (&stops, [_][]const u8{ "held-key", "held-key", "ordered-claim-stop" }, [_]Session{ other, session, session }) |*stop, key, target| {
                try stop.key.set(key);
                try stop.session.set(target.slice());
            }
            var queued: [3]Request = undefined;
            for (&queued) |*other_request| other_request.* = .{ .store = &storage, .fixture = true, .memory = .init(std.testing.allocator), .wake = .{ .context = &wake, .notify = notify } };
            defer for (&queued) |*other_request| other_request.deinit();
            try queued[0].write(.session_stop, &stops[0], {}, .{});
            try std.testing.expect(units[last].receive(false));
            try queued[1].write(.session_stop, &stops[1], {}, .{});
            try queued[2].write(.session_stop, &stops[2], {}, .{});
            try claiming.submit(claim);
            try std.testing.expect(step(&units[0]));
            try std.testing.expect(try claiming.collect() == .redirected);
            try std.testing.expect(!step(&units[0]));
            units[last].settleForTesting();
            _ = try finish(&queued[0], units);
            _ = try finish(&queued[1], units);
            try std.testing.expect((try finish(&queued[2], units)).session_stop == .accepted);
            try std.testing.expect((try finish(claiming, units)).app_claim == null);
        }
    }.run);
}

test "a client app cut-off reuses its page and mutation across scans" {
    try store_testing.forEachEngine(struct {
        const Request = @import("../client_request.zig");
        const Unit = @import("../lane_unit.zig").Unit;

        fn notify(_: *anyopaque) void {}
        fn closed(_: *const anyopaque, _: u64) bool {
            return false;
        }

        fn run(case: *store_testing.Case) !void {
            if (case.engine != .mysql) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLanes(case, &storage, &tmp, &tool_defs.built_in_tool_set);
            defer storage.close() catch unreachable;
            var wake = try @import("../../DispatchWake.zig").init();
            defer wake.deinit();
            const units = try std.testing.allocator.alloc(Unit, storage.lanes().len);
            defer std.testing.allocator.free(units);
            for (storage.lanes(), units) |*lane, *unit| {
                unit.* = .{ .lane = lane };
                unit.attach(wake.sender());
            }
            defer for (units) |*unit| {
                unit.stop();
                unit.detach();
            };
            var request: Request = .{ .store = &storage, .fixture = true, .memory = .init(std.testing.allocator), .wake = .{ .context = &wake, .notify = notify } };
            defer request.deinit();
            var held: usize = 0;
            for (0..32) |scan| {
                try request.submit(.{ .cut_off = .{ .context = &wake, .contains = closed } });
                while (request.state() == .waiting) for (units) |*unit| {
                    if (unit.receive(false)) unit.settleForTesting();
                };
                try std.testing.expect(!(try request.collect()).app_cutoff);
                if (scan == 0) held = request.memory.queryCapacity();
            }
            try std.testing.expectEqual(held, request.memory.queryCapacity());
        }
    }.run);
}

test "concurrent client imports take separate ids, one per source, and share one tool set" {
    try store_testing.forEachEngine(struct {
        const Request = @import("../client_request.zig");
        const Unit = @import("../lane_unit.zig").Unit;
        const history = @import("../domain/history_import.zig");

        fn notify(_: *anyopaque) void {}

        fn finish(request: *Request, units: []Unit) !Request.Result {
            while (true) {
                while (request.state() == .waiting) {
                    var moved = false;
                    for (units) |*unit| {
                        if (!unit.receive(false)) continue;
                        unit.settleForTesting();
                        moved = true;
                    }
                    if (!moved) return error.TestUnexpectedResult;
                }
                const result = try request.collect();
                if (result != .redirected) return result;
            }
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLanes(case, &storage, &tmp, &tool_defs.built_in_tool_set);
            defer storage.close() catch unreachable;
            const host = storage.hostTools().set_id;
            const names = [_][]const u8{ "read_file", "rename_file", "save_file", "touch_file", "write_file" };
            var records: [names.len]tool_defs.Record = undefined;
            var digests: [names.len][32]u8 = undefined;
            for (&records, &digests, names) |*record, *digest, name| {
                record.* = .{ .name = name, .owner = .imported };
                digest.* = tool_defs.recordDigest(record);
            }
            const pair_set: tool_defs.HostToolSet = .{ .records = records[0..2], .digests = digests[0..2] };
            const existing = try @import("../opening.zig").saveImportedToolSet(&storage, &pair_set);
            try std.testing.expectEqual(host, storage.hostTools().set_id);

            const last: u8 = @intCast(storage.lanes().len - 1);
            var homed: [2][2]Session = undefined;
            for (&homed, [_][]const u8{ "apart", "shared" }) |*pair, prefix| for (pair, [_]u8{ 0, last }, 0..) |*session, home, index| {
                var name: [32]u8 = undefined;
                session.* = try sessionHomedOn(&storage, home, try std.fmt.bufPrint(&name, "{s}-{d}", .{ prefix, index }), true);
            };
            var wake = try @import("../../DispatchWake.zig").init();
            defer wake.deinit();
            const units = try std.testing.allocator.alloc(Unit, storage.lanes().len);
            defer std.testing.allocator.free(units);
            for (storage.lanes(), units) |*lane, *unit| {
                unit.* = .{ .lane = lane };
                unit.attach(wake.sender());
            }
            defer for (units) |*unit| {
                unit.stop();
                unit.detach();
            };
            var requests: [2]Request = undefined;
            for (&requests) |*request| request.* = .{ .store = &storage, .fixture = true, .memory = .init(std.testing.allocator), .wake = .{ .context = &wake, .notify = notify } };
            defer for (&requests) |*request| request.deinit();

            for ([_]bool{ false, true }, [_][]const u8{ "apart", "shared" }, &homed) |shared_source, prefix, *sessions| {
                var sources: [2]history.Source = undefined;
                for (&sources, 0..) |*source, index| source.* = .{ .system = "pi-durable", .version = "1", .id = if (shared_source) prefix else if (index == 0) "apart/one" else "apart/two" };
                for (&requests, sessions, sources) |*request, *session, source| try request.importWrite(.import_begin, session.slice(), .{ .source = source, .transcript_version = @as(u32, 1) }, .{});
                try std.testing.expect(units[0].receive(false));
                if (units.len > 1) try std.testing.expect(!units[last].receive(false));
                units[0].settleForTesting();
                const first = (try finish(&requests[0], units)).import_begin.begun;
                const second = (try finish(&requests[1], units)).import_begin;
                if (shared_source) {
                    try std.testing.expectEqual(history.Refusal.source_in_other_session, second.refused);
                } else try std.testing.expect(second.begun.import_id != first.import_id);
            }

            for ([_]usize{ 1, 0, pair_set.records.len, names.len }) |count| {
                const offered: tool_defs.HostToolSet = .{ .records = records[0..count], .digests = digests[0..count] };
                for (&requests) |*request| try request.importWrite(.import_tools, "", &offered, .{});
                var ids: [2]?u64 = @splat(null);
                while (ids[0] == null or ids[1] == null) for (&requests, &ids) |*request, *id| {
                    if (id.* != null) continue;
                    if (request.state() == .waiting) {
                        try std.testing.expect(units[0].receive(false));
                        units[0].settleForTesting();
                    } else {
                        const result = try request.collect();
                        if (result != .redirected) id.* = result.import_tools;
                    }
                };
                try std.testing.expectEqual(ids[0].?, ids[1].?);
                if (count == pair_set.records.len) try std.testing.expectEqual(existing, ids[0].?);
                try requests[0].importWrite(.import_tools, "", &offered, .{});
                try std.testing.expectEqual(ids[0].?, (try finish(&requests[0], units)).import_tools);
                try shared_fixtures.expectToolSetNames(&storage, ids[0].?, names[0..count]);
                try std.testing.expectEqual(host, storage.hostTools().set_id);
                try std.testing.expectEqual(host, try store_testing.queryU64(&storage, "SELECT host_tool_set_id FROM store WHERE slot=1", .{}));
            }
        }
    }.run);
}

test "a refused final MCP catalog write keeps the previous Host tool set" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLanes(case, &storage, &tmp, &tool_defs.built_in_tool_set);
            defer storage.close() catch unreachable;
            const host = storage.hostTools().set_id;
            const sets = try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set", .{});
            switch (case.engine) {
                .sqlite => try store_testing.sqliteExec(storage.sqliteDatabase(), "CREATE TRIGGER refuse_catalog BEFORE UPDATE OF host_tool_set_id ON store BEGIN SELECT raise(ABORT,'catalog refused'); END", .{}),
                .mysql => try @import("../mysql_testing.zig").rawExec(&storage, "CREATE TRIGGER refuse_catalog BEFORE UPDATE ON store FOR EACH ROW SIGNAL SQLSTATE '45000'"),
            }
            const Unit = @import("../lane_unit.zig").Unit;
            var wake = try @import("../../DispatchWake.zig").init();
            defer wake.deinit();
            const unit = try std.testing.allocator.create(Unit);
            defer std.testing.allocator.destroy(unit);
            unit.init(storage.bind());
            unit.attach(wake.sender());
            defer {
                unit.stop();
                unit.detach();
            }
            var catalog = try Unit.Catalog.init(mcp_tool_set);
            while (true) {
                try std.testing.expect(try unit.submit(.{ .mcp_catalog = &catalog }));
                unit.settleForTesting();
                const done = unit.completion().mcp_catalog catch |err| {
                    try std.testing.expectEqual(if (case.engine == .sqlite) error.ValueRefused else error.StatementFailed, err);
                    break;
                };
                try std.testing.expect(!done);
            }
            try std.testing.expectEqual(host, storage.hostTools().set_id);
            try std.testing.expectEqual(host, try store_testing.queryU64(&storage, "SELECT host_tool_set_id FROM store WHERE slot=1", .{}));
            try std.testing.expectEqual(sets, try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set", .{}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_record WHERE name='fetch_page'", .{}));
        }
    }.run);
}

test "a damaged app call answers SessionDamaged and leaves other Sessions working" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try openLanes(case, &storage, &tmp, &tool_defs.built_in_tool_set);
            defer storage.close() catch unreachable;
            const session = try sessionHomedOn(&storage, 0, "damaged-app", true);
            try settleAppCalls(&storage, &tmp, try startAppTurn(&storage, &tmp, session));
            const due = try appCallDue(&storage);
            const handle = storage.appClaimant(1).handle(1);
            const served = [_][32]u8{tool_defs.recordDigest(&.{ .name = "ask", .owner = .app, .description = "Ask.", .input_schema = "{\"type\":\"object\"}" })};
            const call = (try storage.claimAppCall(session.slice(), &served, &handle, due - 1, .{})).?;
            try std.testing.expect((try testing_live.publishActionValue(&storage, &handle, "value-key", "value")) == .accepted);
            try damageAppCall(&storage, call.binding.action_id);
            try std.testing.expectError(error.SessionDamaged, testing_live.publishActionValue(&storage, &handle, "value-key", "value"));
            try std.testing.expectError(error.SessionDamaged, storage.publishActionValueFrom(session.slice()[0..@import("../../session_id.zig").bytes].*, &handle, "value-key", "value", .{}));
            try std.testing.expectError(error.SessionDamaged, storage.heldAppCall(&handle));
            try std.testing.expect(!storage.isFenced());
            const other = try sessionHomedOn(&storage, 0, "healthy", true);
            try std.testing.expect(storage.stopSession(&.{ .session = other, .key = try .from("healthy-stop") }, .{}) == .accepted);
        }
    }.run);
}

test "heldAppCall returns a claim made on lane 1 inside an open group and after commit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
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
                const deferral = storage.queue().groupForTesting();
                defer deferral.end();
                try std.testing.expect((try storage.claimAppCall(session.slice(), &served, &handle, due - 1, .{})) != null);
                try std.testing.expect((try storage.heldAppCall(&handle)) != null);
                try storage.settle();
            }
            try std.testing.expect((try storage.heldAppCall(&handle)) != null);
        }
    }.run);
}

test "nextAppCallDue sees an app call settled on lane 1 inside an open group and after commit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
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
                const deferral = storage.queue().groupForTesting();
                defer deferral.end();
                try settleAppCalls(&storage, &tmp, model);
                inside = try appCallDue(&storage);
                try storage.settle();
            }
            try std.testing.expectEqual(inside, try appCallDue(&storage));
        }
    }.run);
}
