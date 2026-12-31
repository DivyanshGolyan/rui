const std = @import("std");
const testing = @import("../testing.zig");
const fixtures = @import("../tests.zig");
const action = @import("action.zig");
const Store = @import("../Store.zig").Store;
const Binding = @import("../../attempt.zig").ActionAttemptBinding;
const LaneUnit = @import("../lane_unit.zig").Unit;

fn admit(storage: *Store, tmp: *std.testing.TmpDir) !Binding {
    const session = try fixtures.configureTestSessionAsk(storage, "handoff-configure");
    try action.queueTestBash(storage, tmp, session.slice(), "handoff");
    const id = try testing.queryU64(storage, "SELECT action_id FROM action_operation", .{});
    var allow: @import("../../protocol.zig").PermissionDecisionCommand = .{ .session = session, .action_id = id, .decision = .allow_once };
    try allow.key.set("handoff-allow");
    try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
    return (try storage.admitNextActionAttempt(.fromFree(1, true), 30_000, .{})).?.permit.binding;
}

fn acknowledgeAtHome(storage: *Store, binding: Binding) !void {
    var wake = try @import("../../DispatchWake.zig").init();
    defer wake.deinit();
    var unit: LaneUnit = .{ .lane = storage.bindTo(&binding.session) };
    unit.attach(wake.sender());
    defer unit.detach();
    defer unit.stop();
    try std.testing.expect(try unit.submit(.{ .handoff = .{ .binding = binding, .faults = .{} } }));
    unit.settleForTesting();
    try unit.completion().handoff;
}

test "Action handoff publishes only once for the matching live attempt and leaves settlement to the runner" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const binding = try admit(&storage, &tmp);
            const before = storage.recordedGeneration();
            var stale: [4]Binding = @splat(binding);
            stale[0].action_id += 1;
            stale[1].parent_operation_id += 1;
            stale[2].turn_id += 1;
            stale[3].session[0] = if (binding.session[0] == 'a') 'b' else 'a';
            for (stale) |other| try storage.acknowledgeAction(other, .{});
            try std.testing.expectEqual(before, storage.recordedGeneration());
            try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT handed_off FROM action_operation", .{}));

            try acknowledgeAtHome(&storage, binding);
            {
                const changes = storage.lockChanges();
                defer storage.unlockChanges();
                var entries = changes.walk(before).entries;
                const visit = entries.next().?;
                try std.testing.expectEqual(binding.session, visit.session);
                try std.testing.expect(visit.moved and !visit.messaged and !visit.controlled);
                try std.testing.expect(entries.next() == null);
            }
            const saved = storage.recordedGeneration();
            try storage.acknowledgeAction(binding, .{});
            try std.testing.expectEqual(saved, storage.recordedGeneration());
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE handed_off=1 AND resolved_at IS NULL AND sender_handle IS NOT NULL", .{}));
            try std.testing.expectEqual(.effect, (try storage.settleActionAttempt(binding, .succeeded, "done", .{})).outcome);
            try action.expectResolution(&storage, binding.action_id, "succeeded", "done");
        }
    }.run);
}

test "Action handoff skips bypass, stopped and settled attempts without a commit" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]enum { bypass, stopped, settled }{ .bypass, .stopped, .settled }) |state| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const binding = if (state == .bypass) bypass: {
                    const session = try fixtures.configureTestSessionWithMode(&storage, "bypass", "bypass");
                    break :bypass try action.admitTestBash(&storage, &tmp, session.slice(), "bypass");
                } else try admit(&storage, &tmp);
                switch (state) {
                    .bypass => {},
                    .stopped => try action.stopSessionForTesting(&storage, "stop", &binding.session),
                    .settled => _ = try storage.settleActionAttempt(binding, .spawn_failed, "not launched", .{}),
                }
                const before = storage.recordedGeneration();
                try acknowledgeAtHome(&storage, binding);
                try std.testing.expectEqual(before, storage.recordedGeneration());
                try std.testing.expectEqual(0, try testing.queryU64(&storage, "SELECT handed_off FROM action_operation", .{}));
            }
        }
    }.run);
}

test "Action handoff survives reopen without replay and an interrupted save leaves the attempt uncertain" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]bool{ false, true }) |lost| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                const binding = try admit(&storage, &tmp);
                const before = storage.recordedGeneration();
                if (lost) {
                    try std.testing.expectError(error.InjectedCommitFailure, storage.acknowledgeAction(binding, .{ .before_commit = true }));
                    try std.testing.expectEqual(before, storage.recordedGeneration());
                } else try storage.acknowledgeAction(binding, .{});
                try storage.close();
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                try storage.acknowledgeAction(binding, .{});
                try std.testing.expectEqual(@as(u64, @intFromBool(!lost)), try testing.queryU64(&storage, "SELECT handed_off FROM action_operation", .{}));
                try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
                try std.testing.expect(!try storage.recoverOneUncertainAction(.empty()));
                try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='indeterminate' AND attempt_ordinal=1", .{}));
                try std.testing.expect(try storage.admitNextActionAttempt(.fromFree(1, true), 30_000, .{}) == null);
            }
        }
    }.run);
}

test "Action handoff records MCP acceptance independently of the server task handle" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var digests: [fixtures.membership_records.len][32]u8 = undefined;
            const tools = fixtures.membershipToolSet(&digests);
            try testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &tools });
            defer storage.close() catch unreachable;
            var config = try fixtures.bashSessionConfiguration("mcp-configure", "ask");
            config.configuration.tools = try .of(&.{"fetch_page"});
            const session = (try storage.configure(&config, .{})).accepted.session;
            try testing.submitTestMessage(&storage, &tmp, "mcp-message", "mcp-input", session.slice(), "fetch");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try fixtures.settleCallsForTesting(&storage, &tmp, model, "mcp-calls", &.{.{
                .item_id = "fetch",
                .name = "fetch_page",
                .encoded_call_id = "fetch",
                .decoded_call_id = "fetch",
                .encoded_arguments = "{}",
                .decoded_arguments = "{}",
            }});
            const id = try testing.queryU64(&storage, "SELECT action_id FROM action_operation", .{});
            var allow: @import("../../protocol.zig").PermissionDecisionCommand = .{ .session = session, .action_id = id, .decision = .allow_once };
            try allow.key.set("allow-fetch");
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            const selected = (try storage.nextAction(.mcp, .fromFree(1, true))).?;
            const binding = (try storage.admitActionAttempt(selected, 1000, .{})).?.permit.binding;
            try storage.acknowledgeAction(binding, .{});
            try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE handed_off=1 AND task_handed_at IS NULL", .{}));
            const handle: @import("../domain/action_task.zig").Handle = .{ .server = "docs", .task_id = "task", .ttl_ms = null, .poll_interval_ms = null };
            _ = try storage.handActionToServer(binding, handle, .{});
            try std.testing.expectError(error.StaleActionAttemptBinding, storage.handActionToServer(binding, handle, .{}));
            try std.testing.expect(!try storage.recoverOneUncertainAction(.empty()));
            var open: [1]@import("../domain/action_task.zig").Open = undefined;
            try std.testing.expectEqual(1, try storage.readServerTasks(0, &open));
            try std.testing.expectEqualDeep(binding, open[0].binding);
            try std.testing.expectEqualStrings("task", open[0].task_id.slice());
        }
    }.run);
}

test "Action handoff on MySQL replays the save after connection loss without a second publication" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            if (case.engine != .mysql) return;
            inline for (.{ .before_commit, .after_commit }) |drop| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const binding = try admit(&storage, &tmp);
                const before = storage.recordedGeneration();
                const mysql = testing.engineOf(storage.testingLane()).mysql.state;
                mysql.testing_drop = drop;
                try acknowledgeAtHome(&storage, binding);
                try std.testing.expect(mysql.testing_drop == .none);
                try std.testing.expectEqual(before + 1, storage.recordedGeneration());
                try std.testing.expectEqual(1, try testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE handed_off=1 AND attempt_ordinal=1 AND resolved_at IS NULL", .{}));
            }
        }
    }.run);
}
