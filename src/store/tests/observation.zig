const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const change_ring = @import("../../change_ring.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const command_domain = @import("../domain/command.zig");
const store_testing = @import("../testing.zig");
const syncer = @import("../syncer.zig");
const AttemptBinding = store_core.AttemptBinding;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const submitTestMessage = store_testing.submitTestMessage;
const configureTestSessionWithMode = shared_fixtures.configureTestSessionWithMode;
const recoverPairForTesting = shared_fixtures.recoverPairForTesting;
const settleMessagesForTesting = shared_fixtures.settleMessagesForTesting;
const testingSessionReportWithExecution = shared_fixtures.testingSessionReportWithExecution;

test "Message request state has one Host precedence rule" {
    var observed: command_domain.CommandObservation = .{ .status = .rejected, .kind = .{ .message = null } };
    try std.testing.expectEqual(protocol.MessageRequestState.rejected, observed.requestState().?);
    observed.status = .accepted;
    observed.kind.message = .{
        .content = .{ .value = .{ .text = .{ .length = 0, .digest = @splat(0) } } },
        .queue = .{ .admission_id = 1, .state = .queued },
        .work = .{ .state = .{ .idle = .{ .since = 1 } } },
    };
    try std.testing.expectEqual(protocol.MessageRequestState.queued, observed.requestState().?);
    observed.kind.message.?.work.?.state = .{ .approval = .{ .since = 2 } };
    try std.testing.expectEqual(protocol.MessageRequestState.waiting_for_permission, observed.requestState().?);
    const binding: AttemptBinding = .{ .session = "abcdef".*, .turn_id = 3, .operation_id = 4, .attempt_ordinal = 1 };
    observed.kind.message.?.queue.?.state = .{ .processing = binding };
    try std.testing.expectEqual(protocol.MessageRequestState.waiting_for_permission, observed.requestState().?);
    observed.kind.message.?.work.?.state = .{ .working = .{ .since = 3 } };
    try std.testing.expectEqual(protocol.MessageRequestState.processing, observed.requestState().?);
    observed.kind.message.?.work.?.state = .{ .approval = .{ .since = 2 } };
    observed.kind.message.?.queue.?.state = .{ .completed = .{ .binding = binding, .answer = .{ .length = 0, .digest = @splat(0) } } };
    try std.testing.expectEqual(protocol.MessageRequestState.completed, observed.requestState().?);
    observed.kind.message.?.queue.?.state = .{ .failed = .{ .binding = binding, .code = .{} } };
    try std.testing.expectEqual(protocol.MessageRequestState.failed, observed.requestState().?);
    observed.kind.message.?.queue.?.state = .{ .cancelled = .{ .binding = binding, .code = .{} } };
    try std.testing.expectEqual(protocol.MessageRequestState.cancelled, observed.requestState().?);
    observed.kind.message.?.queue.?.state = .{ .excluded = .{ .code = .{} } };
    try std.testing.expectEqual(protocol.MessageRequestState.cancelled, observed.requestState().?);
    observed.kind = .{ .configure = .{} };
    try std.testing.expect(observed.requestState() == null);
    observed.status = .absent;
    try std.testing.expect(observed.requestState() == null);
}

test "Message observation keeps bounded newest Action recovery across continuation and completion" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionWithMode(&storage, "recovery-config", "bypass");
            try submitTestMessage(&storage, &tmp, "recovery-input", "recovery-message", session.slice(), "run commands");
            var observation = try store_testing.observeCommandForTesting(&storage, "recovery-message");
            try std.testing.expectEqual(protocol.MessageRequestState.queued, observation.requestState().?);
            try std.testing.expect(observation.kind.message.?.admitted_at > 0);
            try std.testing.expect(observation.kind.message.?.work != null);
            try std.testing.expectEqual(@as(u8, 0), observation.kind.message.?.recovery.count);
            var ids: [6]u64 = undefined;
            var operations: [3]u64 = undefined;
            var turn: u64 = 0;
            for (0..3) |i| {
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                if (i == 0) turn = binding.turn_id;
                try std.testing.expectEqual(turn, binding.turn_id);
                operations[i] = binding.operation_id;
                var prefix: [32]u8 = undefined;
                const pair = try recoverPairForTesting(&storage, &tmp, binding, try std.fmt.bufPrint(&prefix, "recovery-{d}", .{i}));
                @memcpy(ids[i * 2 ..][0..2], &pair);
                observation = try store_testing.observeCommandForTesting(&storage, "recovery-message");
                const recovery = &observation.kind.message.?.recovery;
                try std.testing.expectEqual(@as(u8, @intCast(@min((i + 1) * 2, 4))), recovery.count);
                try std.testing.expectEqual(i == 2, recovery.more);
                try std.testing.expectEqual(pair[1], recovery.calls[0].action_id);
                try std.testing.expectEqual(binding.operation_id, recovery.calls[0].operation_id);
                try std.testing.expectEqual(@as(u64, 1), recovery.calls[0].call);
                try std.testing.expectEqualStrings("Run second command", recovery.calls[0].description.?.slice());
                try std.testing.expect(recovery.calls[0].at > 0);
            }
            const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleMessagesForTesting(&storage, &tmp, continuation, 1, false, null);
            observation = try store_testing.observeCommandForTesting(&storage, "recovery-message");
            try std.testing.expectEqual(protocol.MessageRequestState.completed, observation.requestState().?);
            try std.testing.expect(observation.kind.message.?.work == null);
            try std.testing.expectEqual(continuation.operation_id, observation.kind.message.?.queue.?.state.completed.binding.operation_id);
            const recovery = &observation.kind.message.?.recovery;
            for (recovery.calls[0..recovery.count], 0..) |call, i| {
                try std.testing.expectEqual(ids[5 - i], call.action_id);
                try std.testing.expectEqual(operations[(5 - i) / 2], call.operation_id);
            }
            try submitTestMessage(&storage, &tmp, "recovery-next-input", "recovery-next", session.slice(), "next");
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var newer = try store_testing.observeCommandForTesting(&storage, "recovery-next");
            try std.testing.expectEqual(@as(u8, 0), newer.kind.message.?.recovery.count);
            _ = try recoverPairForTesting(&storage, &tmp, next, "recovery-next-calls");
            newer = try store_testing.observeCommandForTesting(&storage, "recovery-next");
            try std.testing.expectEqual(@as(u8, 2), newer.kind.message.?.recovery.count);
            observation = try store_testing.observeCommandForTesting(&storage, "recovery-message");
            try std.testing.expectEqual(ids[5], observation.kind.message.?.recovery.calls[0].action_id);
        }
    }.run);
}

test "observation since sibling Session commit advances an unchanged token" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("observe-parent", "", workspace, "model-a");
            const parent = try storage.configure(&create, .{});
            try std.testing.expect(parent == .accepted);
            var observed: store_core.Observed = undefined;
            try storage.observeCommand("observe-parent", null, &observed);
            try std.testing.expect(observed == .full);
            const token = observed.full.token.?;
            try std.testing.expectEqualSlices(u8, parent.accepted.session.slice(), &token.session);
            try std.testing.expectEqual(storage.commit_generation.load(.acquire), token.generation);
            try storage.observeCommand("observe-parent", token, &observed);
            try std.testing.expect(observed == .not_modified);
            try std.testing.expectEqualDeep(token, observed.not_modified);

            var sibling = try completeConfiguration("observe-sibling", "", workspace, "model-a");
            try std.testing.expect(try storage.configure(&sibling, .{}) == .accepted);
            const generation = storage.commit_generation.load(.acquire);
            try std.testing.expect(generation > token.generation);
            try storage.observeCommand("observe-parent", token, &observed);
            try std.testing.expect(observed == .not_modified);
            try std.testing.expectEqualDeep(token.at(generation), observed.not_modified);
        }
    }.run);
}

test "observation since own Session commit reads full at its generation" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("observe-own", "", workspace, "model-a");
            const parent = try storage.configure(&create, .{});
            try std.testing.expect(parent == .accepted);
            var observed: store_core.Observed = undefined;
            try storage.observeCommand("observe-own", null, &observed);
            try std.testing.expect(observed == .full);
            const token = observed.full.token.?;
            var update = try completeConfiguration("observe-update", parent.accepted.session.slice(), workspace, "model-a");
            update.configuration.label.state = .value;
            try update.configuration.label.value.set("Changed");
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            const generation = storage.commit_generation.load(.acquire);
            try std.testing.expect(generation > token.generation);
            try storage.observeCommand("observe-own", token, &observed);
            try std.testing.expect(observed == .full);
            try std.testing.expectEqualDeep(token.at(generation), observed.full.token.?);
            try std.testing.expectEqual(protocol.CommandObservationStatus.accepted, observed.full.observation.status);
            try std.testing.expectEqualStrings(parent.accepted.session.slice(), observed.full.observation.target.slice());
        }
    }.run);
}

test "observation since falls back for foreign future uncovered and restarted tokens" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var saved: change_ring.SessionToken = undefined;
            {
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var create = try completeConfiguration("observe-fallback", "", workspace, "model-a");
                try std.testing.expect(try storage.configure(&create, .{}) == .accepted);
                var observed: store_core.Observed = undefined;
                try storage.observeCommand("observe-fallback", null, &observed);
                try std.testing.expect(observed == .full);
                saved = observed.full.token.?;
                var foreign = saved;
                foreign.instance[0] ^= 1;
                try expectFull(&storage, foreign, saved, &observed);
                try expectFull(&storage, saved.at(saved.generation + 1), saved, &observed);

                var sibling = try completeConfiguration("observe-fallback-sibling", "", workspace, "model-a");
                try std.testing.expect(try storage.configure(&sibling, .{}) == .accepted);
                const generation = storage.commit_generation.load(.acquire);
                {
                    const changes = storage.lockChanges();
                    defer storage.unlockChanges();
                    changes.forget(generation);
                    try std.testing.expect(changes.walk(saved.generation) == .forgotten);
                }
                try expectFull(&storage, saved, saved.at(generation), &observed);
            }
            {
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var observed: store_core.Observed = undefined;
                try storage.observeCommand("observe-fallback", saved, &observed);
                try std.testing.expect(observed == .full);
                const token = observed.full.token.?;
                try std.testing.expect(!std.mem.eql(u8, &saved.instance, &token.instance));
                try std.testing.expectEqualSlices(u8, &storage.instance, &token.instance);
                try std.testing.expectEqualSlices(u8, &saved.session, &token.session);
                try std.testing.expectEqual(storage.commit_generation.load(.acquire), token.generation);
            }
        }

        fn expectFull(storage: *Store, since: change_ring.SessionToken, expected: change_ring.SessionToken, observed: *store_core.Observed) !void {
            try storage.observeCommand("observe-fallback", since, observed);
            try std.testing.expect(observed.* == .full);
            try std.testing.expectEqualDeep(expected, observed.full.token.?);
            try std.testing.expectEqual(protocol.CommandObservationStatus.accepted, observed.full.observation.status);
        }
    }.run);
}

test "observation since leaves absent and non Session targets untokened and reports fencing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var observed: store_core.Observed = undefined;
            try storage.observeCommand("observe-absent", null, &observed);
            try std.testing.expect(observed == .full);
            try std.testing.expectEqual(protocol.CommandObservationStatus.absent, observed.full.observation.status);
            try std.testing.expect(observed.full.token == null);
            var request: wire_request.ConfigureCommand = .{ .preset = .{} };
            try request.key.set("observe-no-session");
            try request.preset.?.set("missing");
            const rejected = try storage.configureWithPreset(&request, &.{ .request_digest = request.presetRequestDigest(), .rejection = .unknown_preset }, .{});
            try std.testing.expect(rejected == .rejected);
            try storage.observeCommand("observe-no-session", null, &observed);
            try std.testing.expect(observed == .full);
            try std.testing.expectEqual(protocol.CommandObservationStatus.rejected, observed.full.observation.status);
            try std.testing.expect(!protocol.validSessionId(observed.full.observation.target.slice()));
            try std.testing.expect(observed.full.token == null);

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("observe-before-fence", "", workspace, "model-a");
            try std.testing.expect(try storage.configure(&create, .{}) == .accepted);
            try storage.observeCommand("observe-before-fence", null, &observed);
            try std.testing.expect(observed == .full);
            const token = observed.full.token.?;
            var failed = try completeConfiguration("observe-fence", "", workspace, "model-a");
            try std.testing.expect(try storage.configure(&failed, .{ .before_commit = true }) == .infrastructure_failure);
            try std.testing.expectError(error.MultiLaneDispatchUnavailable, storage.observeCommand("observe-before-fence", token, &observed));
            try std.testing.expectError(error.MultiLaneDispatchUnavailable, storage.observeCommand("observe-before-fence", null, &observed));
        }
    }.run);
}

const Serving = struct {
    const Unit = @import("../lane_unit.zig").Unit;
    units: [store_core.compiled_lanes]Unit = undefined,
    wakes: [store_core.compiled_lanes]@import("../../DispatchWake.zig") = undefined,
    count: usize = 0,

    fn attach(serving: *Serving, storage: *Store) !void {
        for (storage.lanes(), 0..) |*lane, index| {
            serving.wakes[index] = try .init();
            serving.units[index] = .{ .lane = lane };
            serving.units[index].attach(serving.wakes[index].sender());
            serving.count += 1;
        }
    }

    fn detach(serving: *Serving) void {
        for (serving.units[0..serving.count], serving.wakes[0..serving.count]) |*unit, *wake| {
            unit.stop();
            unit.detach();
            wake.deinit();
        }
    }

    fn sweep(serving: *Serving) usize {
        var loans: usize = 0;
        for (serving.units[0..serving.count]) |*unit| {
            if (!unit.receive(false)) continue;
            loans += 1;
            while (!unit.idle()) if (!unit.advance()) unit.awaitForTesting();
        }
        return loans;
    }
};

const Reader = struct {
    storage: *Store,
    key: []const u8,
    observed: store_core.Observed = undefined,
    result: anyerror!void = error.NoReply,
    done: std.atomic.Value(bool) = .init(false),

    fn run(reader: *Reader) void {
        reader.result = reader.storage.observeCommand(reader.key, null, &reader.observed);
        reader.done.store(true, .release);
    }

    fn serve(reader: *Reader, serving: *Serving) !usize {
        const thread = try std.Thread.spawn(.{}, run, .{reader});
        defer thread.join();
        var loans: usize = 0;
        while (!reader.done.load(.acquire)) {
            const moved = serving.sweep();
            loans += moved;
            if (moved == 0) try std.Thread.yield();
        }
        try reader.result;
        return loans;
    }
};

test "a serving observation reads on where the Session lives" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionWithMode(&storage, "observe-home", "bypass");
            var serving: Serving = .{};
            try serving.attach(&storage);
            defer serving.detach();
            var reader: Reader = .{ .storage = &storage, .key = "observe-home" };
            try std.testing.expectEqual(1, try reader.serve(&serving));
            try std.testing.expectEqualSlices(u8, session.slice(), &reader.observed.full.token.?.session);
            var absent: Reader = .{ .storage = &storage, .key = "observe-nothing" };
            try std.testing.expectEqual(1, try absent.serve(&serving));
            try std.testing.expect(absent.observed.full.observation.status == .absent);
            try std.testing.expect(absent.observed.full.token == null);
        }
    }.run);
}

test "a serving observation waits for a mutation of its Session queued before it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionWithMode(&storage, "observe-held", "bypass");
            try submitTestMessage(&storage, &tmp, "observe-held-input", "observe-held-message", session.slice(), "question");
            var serving: Serving = .{};
            try serving.attach(&storage);
            defer serving.detach();
            const home = storage.bindToRef(session.slice());
            const id = session.slice()[0..change_ring.id_bytes].*;
            try home.orderRecovery(id);
            var command: protocol.SessionStopCommand = .{};
            try command.key.set("observe-held-stop");
            try command.session.set(session.slice());
            var cancelled: command_domain.CancellationBatch = undefined;
            var stop: store_core.Mutation(command_domain.StopSession) = .{ .input = .ofStop(&command, &cancelled), .faults = .{} };
            try std.testing.expect(try home.enqueue(&stop.loan, session.slice(), .fixture));
            var reader: Reader = .{ .storage = &storage, .key = "observe-held-message" };
            const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
            var recovered = false;
            defer {
                if (!recovered) home.recovered(id);
                while (!reader.done.load(.acquire)) _ = serving.sweep();
                thread.join();
            }
            var loans: usize = 0;
            while (loans == 0) loans += serving.sweep();
            for (0..100) |_| {
                loans += serving.sweep();
                try std.Thread.yield();
            }
            try std.testing.expectEqual(1, loans);
            try std.testing.expect(!reader.done.load(.acquire) and !stop.loan.returned());
            home.recovered(id);
            recovered = true;
            while (!reader.done.load(.acquire)) _ = serving.sweep();
            try reader.result;
            try std.testing.expect(stop.loan.returned() and stop.reply == .accepted);
            try std.testing.expectEqual(protocol.MessageRequestState.cancelled, reader.observed.full.observation.requestState().?);
        }
    }.run);
}

test "store.mysql a serving observation takes a second trip only for a Session on another lane" {
    if (store_core.compiled_lanes < 2 or !try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = 2 });
    defer storage.close() catch unreachable;
    var keys: [16][16]u8 = undefined;
    const session = try store_testing.configureTestSession(&storage, "observe-lanes");
    for (&keys, 0..) |*key, index| {
        _ = try std.fmt.bufPrint(key, "observe-lane-{d:0>3}", .{index});
        try store_testing.submitTestMessage(&storage, &tmp, key, key, session.slice(), "hello");
    }
    var serving: Serving = .{};
    try serving.attach(&storage);
    defer serving.detach();
    var seen: std.StaticBitSet(3) = .empty;
    for (&keys) |*key| {
        var reader: Reader = .{ .storage = &storage, .key = key };
        const trips: usize = if (storage.bindRoot(key) == storage.bindToRef(session.slice())) 1 else 2;
        try std.testing.expectEqual(trips, try reader.serve(&serving));
        seen.set(trips);
        const full = &reader.observed.full;
        try std.testing.expect(full.observation.status == .accepted);
        try std.testing.expectEqualSlices(u8, session.slice(), &full.token.?.session);
    }
    try std.testing.expectEqual(2, seen.count());
}

test "activity since sibling commit preserves end and own commit returns new items" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("activity-token-parent", "", workspace, "model-a");
            const parent = (try storage.configure(&create, .{})).accepted.session;
            var request: protocol.ActivityPage = .{};
            try request.session.set(parent.slice());
            var page: protocol.ActivityFacts = undefined;
            try storage.activityPage(&request, &page);
            try std.testing.expect(!page.not_modified);
            const token = page.token.?;
            const end = page.end;
            request.position = end;
            request.since = token;
            try storage.activityPage(&request, &page);
            try std.testing.expect(page.not_modified);
            try std.testing.expectEqualDeep(token, page.token.?);
            try std.testing.expectEqual(end, page.end);
            request.end = end;
            try storage.activityPage(&request, &page);
            try std.testing.expect(!page.not_modified);
            try std.testing.expect(page.token == null);
            request.end = null;
            request.direction = .backward;
            try storage.activityPage(&request, &page);
            try std.testing.expect(!page.not_modified);
            try std.testing.expect(page.token == null);
            request.direction = .forward;
            var sibling = try completeConfiguration("activity-token-sibling", "", workspace, "model-a");
            const sibling_session = (try storage.configure(&sibling, .{})).accepted.session;
            try storage.activityPage(&request, &page);
            try std.testing.expect(page.not_modified);
            try std.testing.expectEqualDeep(token.at(storage.commit_generation.load(.acquire)), page.token.?);
            try std.testing.expectEqual(end, page.end);
            var update = try completeConfiguration("activity-token-update", parent.slice(), workspace, "model-a");
            update.configuration.label.state = .value;
            try update.configuration.label.value.set("Own change");
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try storage.activityPage(&request, &page);
            try std.testing.expect(!page.not_modified);
            try std.testing.expect(page.count > 0);
            try std.testing.expectEqualDeep(token.at(storage.commit_generation.load(.acquire)), page.token.?);
            var second_update = try completeConfiguration("activity-token-second-update", parent.slice(), workspace, "model-a");
            second_update.configuration.label.state = .value;
            try second_update.configuration.label.value.set("Second own change");
            try std.testing.expect(try storage.configure(&second_update, .{}) == .accepted);
            request.position = 0;
            request.limit = 1;
            request.since = null;
            try storage.activityPage(&request, &page);
            try std.testing.expect(page.more);
            try std.testing.expect(page.token == null);
            request.position = end;
            request.limit = protocol.ActivityPage.items;
            request.since = token;
            try submitTestMessage(&storage, &tmp, "activity-token-message", "activity-token-message", parent.slice(), "new item");
            try storage.activityPage(&request, &page);
            try std.testing.expect(!page.not_modified);
            try std.testing.expect(page.end > end);
            try std.testing.expect(page.count > 0);
            try std.testing.expect(page.token == null);
            var found = false;
            for (page.items[0..page.count]) |*item| {
                found = found or item.value == .admission;
            }
            try std.testing.expect(found);
            request.since.?.session = sibling_session.slice()[0..protocol.session_id_bytes].*;
            try storage.activityPage(&request, &page);
            try std.testing.expect(!page.not_modified);
        }
    }.run);
}

test "activity page is not_modified exactly while its since token still matches the Session" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("activity-flag-parent", "", workspace, "model-a");
            const parent = (try storage.configure(&create, .{})).accepted.session;
            var request: protocol.ActivityPage = .{};
            try request.session.set(parent.slice());
            var page: protocol.ActivityFacts = undefined;
            try storage.activityPage(&request, &page);
            try std.testing.expect(!page.not_modified);
            const token = page.token.?;
            request.position = page.end;
            request.since = token;
            try storage.activityPage(&request, &page);
            try std.testing.expect(page.not_modified);
            try std.testing.expectEqualDeep(token, page.token.?);
            request.since = null;
            try storage.activityPage(&request, &page);
            try std.testing.expect(!page.not_modified);
        }
    }.run);
}

test "Current remains full when execution changes without a Session commit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("current-uncacheable", "", workspace, "model-a");
            const session = (try storage.configure(&create, .{})).accepted.session;
            const generation = storage.commit_generation.load(.acquire);
            for ([_]usize{ 0, 1 }) |occupied| {
                const bytes = try testingSessionReportWithExecution(&storage, &tmp, session.slice(), 1024 * 1024, .current, .{
                    .dispatch_fenced = occupied != 0,
                    .custody_occupied = occupied,
                    .scratch_used_bytes = occupied * 4096,
                });
                defer std.testing.allocator.free(bytes);
                const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                defer parsed.deinit();
                const object = parsed.value.object;
                try std.testing.expectEqualStrings("full", object.get("delta").?.string);
                try std.testing.expect(object.get("since").? == .null);
                const execution = object.get("execution").?.object;
                try std.testing.expectEqual(occupied != 0, execution.get("dispatch_fenced").?.bool);
                try std.testing.expectEqualStrings(if (occupied == 0) "0" else "1", execution.get("custody_occupied").?.string);
                try std.testing.expectEqualStrings(if (occupied == 0) "0" else "4096", execution.get("scratch_used_bytes").?.string);
                try std.testing.expectEqual(generation, storage.commit_generation.load(.acquire));
            }
        }
    }.run);
}

fn releaseStall(io: std.Io, stall: *syncer.Syncer.Stall) void {
    stall.waiting.waitUncancelable(io);
    stall.open.set(io);
}

const Probe = enum { read, settle };

fn expectStalledProbe(case: *store_testing.Case, storage: *Store, count: u8, arena: std.mem.Allocator, probe: Probe) !void {
    var stall: syncer.Syncer.Stall = .{};
    const releaser = try std.Thread.spawn(.{}, releaseStall, .{ std.testing.io, &stall });
    defer releaser.join();
    defer {
        stall.waiting.set(std.testing.io);
        stall.open.set(std.testing.io);
    }
    const sqlite_engine = case.engine == .sqlite;
    if (sqlite_engine) {
        try std.testing.expect(storage.syncerForTesting().thread != null);
        storage.syncerForTesting().testing_stall = &stall;
    }
    defer if (sqlite_engine) {
        storage.syncerForTesting().testing_stall = null;
    };
    const before = storage.commitGeneration();
    const session = deferred: {
        const deferral = storage.queue().groupForTesting();
        defer deferral.end();
        break :deferred try store_testing.configureTestSessionHomedOn(storage, count - 1, count, switch (probe) {
            .read => "unowned-read",
            .settle => "unowned-settle",
        });
    };
    switch (probe) {
        .read => _ = try storage.readAgentsMdLatest(arena, session.slice()),
        .settle => try storage.settle(),
    }
    try std.testing.expect(storage.settledGeneration() > before);
    try std.testing.expectEqual(storage.commitGeneration(), storage.settledGeneration());
}

test "unowned writes, reads and settle wait for their syncs off the queue" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const count: u8 = @intCast(storage.lanes().len);
            _ = try store_testing.configureTestSessionHomedOn(&storage, count - 1, count, "unowned-wait");
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            _ = try storage.readModelCatalog(arena.allocator(), .{ .providers = &.{"openai"} });
            try storage.settle();
            try expectStalledProbe(case, &storage, count, arena.allocator(), .read);
            try expectStalledProbe(case, &storage, count, arena.allocator(), .settle);
            try std.testing.expect(!storage.queue().lockedForTesting());
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(@as(usize, 0), storage.queue().testing.locked_waits);
        }
    }.run);
}

test "settle on a fenced Store returns StoreFenced and stays fenced" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const count: u8 = @intCast(storage.lanes().len);
            _ = try store_testing.configureTestSessionHomedOn(&storage, count - 1, count, "settle-fenced");
            store_core.fence(&storage, error.CanonicalStorageFull) catch {};
            try std.testing.expectError(error.StoreFenced, storage.settle());
            try std.testing.expect(storage.isFenced());
        }
    }.run);
}

test "command replies and server tasks saved before format 190 read the same after the upgrade" {
    const old_store = @import("../old_store.zig");
    const columns = "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,action_id,pinned,selection,selection_position) VALUES";
    const digest = "',X'0000000000000000000000000000000000000000000000000000000000000000',1,'',0,0,";
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try old_store.openAt(case, &storage, &tmp, std.testing.io, &.{ .format = 189, .sql = .neutral("INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,missing_settings) VALUES('old-incomplete',1,'',X'e983bd4a7dce4a1ec777d065815928f654ac824dc57a57b397b8f78e7a4ede3a',0,'missing_settings',0,0,905,5);" ++ columns ++
                "('old-pin',7,'brhkcj" ++ digest ++ "900,NULL,1,NULL,NULL),('old-unpin',7,'brhkcj" ++ digest ++ "901,NULL,0,NULL,NULL)," ++
                "('old-background',8,'brhkcj" ++ digest ++ "902,1,NULL,'background',5),('old-final',8,'brhkcj" ++ digest ++ "903,1,NULL,'final',4)," ++
                "('old-refused',8,'brhkcj" ++ digest ++ "904,1,NULL,NULL,NULL);" ++
                "UPDATE action_operation SET task_server='docs',task_id='a\"b',task_ttl_ms=60000,task_poll_interval_ms=2500,task_handed_at=1793781720,attempt_ordinal=1 WHERE action_id=2") });
            defer storage.close() catch unreachable;
            var incomplete: wire_request.ConfigureCommand = .{};
            try incomplete.key.set("old-incomplete");
            const refused = try storage.configure(&incomplete, .{});
            try std.testing.expect(refused.rejected.replayed);
            try std.testing.expectEqual(.missing_settings, refused.rejected.code);
            try std.testing.expectEqual(5, refused.rejected.missing.?.stored());
            for ([_][]const u8{ "old-pin", "old-unpin" }, [_]bool{ true, false }) |key, pinned| {
                try std.testing.expectEqual(pinned, (try store_testing.observeCommandForTesting(&storage, key)).kind.session_pin.?.pinned);
            }
            try std.testing.expectEqual(.allow_once, (try store_testing.observeCommandForTesting(&storage, "fixture-allow")).kind.permission_decision.decision);
            const Selection = @import("../../action_control.zig").Selection;
            for ([_][]const u8{ "old-background", "old-final", "old-refused" }, [_]?Selection{ .{ .kind = .background, .position = 5 }, .{ .kind = .final, .position = 4 }, null }) |key, selection| {
                try std.testing.expectEqualDeep(selection, (try store_testing.observeCommandForTesting(&storage, key)).kind.action_background.selection);
            }
            var open: [2]@import("../domain/action_task.zig").Open = undefined;
            try std.testing.expectEqual(1, try storage.readServerTasks(0, &open));
            try std.testing.expectEqual(2, open[0].binding.action_id);
            try std.testing.expectEqualStrings("docs", open[0].server.slice());
            try std.testing.expectEqualStrings("a\"b", open[0].task_id.slice());
            try std.testing.expectEqual(60000, open[0].ttl_ms);
            try std.testing.expectEqual(2500, open[0].poll_interval_ms);
            try std.testing.expectEqual(1793781720, open[0].handed_at);
        }
    }.run);
}
