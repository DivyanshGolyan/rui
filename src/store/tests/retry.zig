const std = @import("std");
const retry_policy = @import("../../retry_policy.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const action_domain = @import("../domain/action.zig");
const store_testing = @import("../testing.zig");
const ActiveOperationFilter = action_domain.ActiveOperationFilter;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;

test "retry settlement adds actual entropy after the provider deadline" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var scheduled: ?u64 = 1;
            try std.testing.expect((try storage.tryAdmitNextModelRetry(ActiveOperationFilter.empty(), .{}, &scheduled)) == null);
            try std.testing.expectEqual(@as(?u64, null), scheduled);
            const session = try configureTestSession(&storage, "jitter-config");
            try submitTestMessage(&storage, &tmp, "jitter-input", "jitter-message", session.slice(), "retry");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const Fixed = struct {
                fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
                    return .{ .nanoseconds = 31_000_000_000 };
                }
                fn random(_: ?*anyopaque, bytes: []u8) void {
                    const draw: u64 = 499;
                    @memcpy(bytes, std.mem.asBytes(&draw));
                }
            };
            var vtable = std.testing.io.vtable.*;
            vtable.now = Fixed.now;
            vtable.random = Fixed.random;
            storage.io.vtable = &vtable;
            defer storage.io = std.testing.io;
            try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = .{
                .waits_ms = retry_policy.default_waits_ms,
                .retry_after_ms = 7_000,
                .retry_after_deadline_ms = 40_000,
            } }, .{});
            try std.testing.expectEqual(@as(u64, 40_500), try store_testing.queryU64(&storage, "SELECT retry_due_at_ms FROM model_call", .{}));
            const rounds = storage.testing_content_work.rounds;
            try std.testing.expect((try storage.tryAdmitNextModelRetry(ActiveOperationFilter.empty(), .{}, &scheduled)) == null);
            try std.testing.expectEqual(@as(?u64, 40_500), scheduled);
            try std.testing.expectEqual(rounds + 1, storage.testing_content_work.rounds);
        }
    }.run);
}

test "native replay exclusion retry prefix yields to earlier newly due or no longer active calls" {
    try store_testing.forEachEngine(struct {
        fn clockBefore(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .{ .nanoseconds = 31000 * std.time.ns_per_ms };
        }
        fn clockAt(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .{ .nanoseconds = 32000 * std.time.ns_per_ms };
        }
        fn matches(context: *const anyopaque, operation: u64) bool {
            const id: *const u64 = @ptrCast(@alignCast(context));
            return id.* == operation;
        }
        fn run(case: *store_testing.Case) !void {
            const Scenario = enum { active, crossing, continuation, held_active };
            for ([_]Scenario{ .active, .crossing, .continuation, .held_active }) |scenario| {
                const active = scenario == .active;
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const peer = try configureTestSession(&storage, "peer-create");
                try submitTestMessage(&storage, &tmp, "peer", "peer", peer.slice(), "retry first");
                const earlier = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(earlier, .{ .uncorrelated = "temporary" }, .{ .retryable = .{ .waits_ms = @splat(60000) } }, .{});
                var workspace: [@import("../../protocol.zig").max_workspace_bytes]u8 = undefined;
                var command = try store_testing.completeConfiguration("late-create", "", try store_testing.canonicalCwd(std.testing.io, &workspace), "gpt-6.3-astra");
                command.configuration.reasoning_effort.state = .value;
                try command.configuration.reasoning_effort.value.set("medium");
                const session = (try storage.configure(&command, .{})).accepted.session;
                try submitTestMessage(&storage, &tmp, "late", "late", session.slice(), "compact first");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
                const compact = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try store_testing.settleCompactionForTesting(&storage, &tmp, compact, &.{.compaction});
                const frozen = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(frozen, .{ .uncorrelated = "temporary" }, .{ .retryable = .{ .waits_ms = @splat(60000) } }, .{});
                const tail = try configureTestSession(&storage, "tail-create");
                try submitTestMessage(&storage, &tmp, "tail", "tail", tail.slice(), "retry last");
                const later = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(later, .{ .uncorrelated = "temporary" }, .{ .retryable = .{ .waits_ms = @splat(60000) } }, .{});
                try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE operation_id=?1", .{later.operation_id});
                try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=?2 WHERE operation_id=?1", .{ earlier.operation_id, @as(u64, if (active) 1 else 32000) });
                try store_testing.exec(&storage, "UPDATE model_call SET reasoning_effort='persistent',effort_update=1,retry_due_at_ms=1 WHERE operation_id=?1", .{frozen.operation_id});
                const work = try storage.dispatchWork(false, .fromFree(1, true));
                try std.testing.expect(work.retry);
                var vtable = std.testing.io.vtable.*;
                vtable.now = clockBefore;
                storage.io.vtable = &vtable;
                defer storage.io = std.testing.io;
                var due: ?u64 = null;
                const filter: ActiveOperationFilter = if (active) .{ .context = &earlier.operation_id, .containsFn = matches, .maximum_exclusions = 1 } else .empty();
                try std.testing.expect(try storage.tryAdmitNextModelRetryStep(filter, .{}, &due) == .progress);
                try std.testing.expectEqual(!active, storage.identities().ready.retry_prefix != null);
                if (!active) try std.testing.expectEqual(@as(?u64, 32000), due);
                if (scenario == .held_active) {
                    const exclude: ActiveOperationFilter = .{ .context = &later.operation_id, .containsFn = matches, .maximum_exclusions = 1 };
                    try std.testing.expect((try storage.tryAdmitNextModelRetry(exclude, .{}, &due)) == null);
                    try std.testing.expect(storage.identities().ready.retry_prefix == null);
                }
                if (scenario != .continuation) vtable.now = clockAt;
                const next = (try storage.tryAdmitNextModelRetry(.empty(), .{}, &due)).?.permit.binding;
                try std.testing.expectEqual(if (scenario == .continuation) later.operation_id else earlier.operation_id, next.operation_id);
                try std.testing.expect(storage.identities().ready.retry_prefix == null);
                try std.testing.expectEqual(@as(u64, 2), next.attempt_ordinal);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT attempt_ordinal FROM model_call WHERE operation_id=?1", .{frozen.operation_id}));
            }
        }
    }.run);
}

test "a full page of frozen retry holds goes idle and admits a late peer" {
    try store_testing.forEachEngine(struct {
        const Shape = @import("../tests.zig").RoundMeter.QueryShape;
        const Id = @import("../../change_ring.zig").Id;
        const held = 102;

        fn report(case: *const store_testing.Case, storage: *Store, phase: []const u8, before: Shape) !void {
            if (case.rerun) return;
            const after = Shape.snapshot(storage);
            try after.checkForward(before);
            const delta = after.since(before);
            if (case.engine == .mysql) try std.testing.expectEqual(delta.expected(), delta.queries);
            std.debug.print("retry holds={d} engine={s} phase={s} mysql_messages={d} access_passes={d} identity={d} content={d} controls={d} prefix_only={d}\n", .{
                held, @tagName(case.engine), phase, delta.queries, delta.access_passes, delta.identity_passes, delta.content_queries, delta.controls, delta.prefix_only,
            });
        }

        fn seed(storage: *Store, tmp: *std.testing.TmpDir, index: usize) !Id {
            var key: [64]u8 = undefined;
            var workspace: [@import("../../protocol.zig").max_workspace_bytes]u8 = undefined;
            var command = try store_testing.completeConfiguration(try std.fmt.bufPrint(&key, "create-{d}", .{index}), "", try store_testing.canonicalCwd(std.testing.io, &workspace), "gpt-6.3-astra");
            command.configuration.reasoning_effort.state = .value;
            try command.configuration.reasoning_effort.value.set("medium");
            const session = (try storage.configure(&command, .{})).accepted.session;
            const input = try std.fmt.bufPrint(&key, "input-{d}", .{index});
            try submitTestMessage(storage, tmp, input, input, session.slice(), "compact first");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            const compact = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.settleCompactionForTesting(storage, tmp, compact, &.{.compaction});
            const frozen = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(frozen, .{ .uncorrelated = "temporary" }, .{ .retryable = .{ .waits_ms = @splat(3600000) } }, .{});
            return session.slice()[0..@sizeOf(Id)].*;
        }

        fn active(context: *const anyopaque, operation: u64) bool {
            const id: *const u64 = @ptrCast(@alignCast(context));
            return id.* == operation;
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var ids: [held]Id = undefined;
            {
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                for (&ids, 0..) |*id, index| id.* = try seed(&storage, &tmp, index);
                try store_testing.exec(&storage, "UPDATE model_call SET reasoning_effort='persistent',effort_update=1,retry_due_at_ms=1 WHERE resolution_code IS NULL AND retry_due_at_ms>0", .{});
            }
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const generation = storage.commitGeneration();
            const cold = Shape.snapshot(&storage);
            try std.testing.expect((try storage.dispatchWork(false, .fromFree(1, true))).retry);
            try report(case, &storage, "reopen-survey", cold);
            var due: ?u64 = null;
            const first = Shape.snapshot(&storage);
            for (ids, 0..) |id, index| {
                try std.testing.expect(try storage.tryAdmitNextModelRetryStep(.empty(), .{}, &due) == .progress);
                try std.testing.expect(storage.replayStatusHeld(id) == .incompatible_history);
                try std.testing.expectEqual(generation + index + 1, storage.commitGeneration());
                try std.testing.expect(due == null);
                if (index == 0) try report(case, &storage, "first-hold", first);
            }
            try report(case, &storage, "all-holds", first);
            const quiesce = Shape.snapshot(&storage);
            try std.testing.expect(!(try storage.dispatchWork(false, .fromFree(1, true))).retry);
            try report(case, &storage, "quiesce", quiesce);
            const idle_generation = storage.commitGeneration();
            const idle = Shape.snapshot(&storage);
            for (0..20) |_| try std.testing.expect(!(try storage.dispatchWork(false, .fromFree(1, true))).retry);
            try report(case, &storage, "20-explicit-surveys", idle);
            try std.testing.expectEqual(idle_generation, storage.commitGeneration());
            for (ids) |id| try std.testing.expect(storage.replayStatusHeld(id) == .incompatible_history);

            const peer = try configureTestSession(&storage, "peer-create");
            try submitTestMessage(&storage, &tmp, "peer", "peer", peer.slice(), "ready");
            const later = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(later, .{ .uncorrelated = "temporary" }, .{ .retryable = .{ .waits_ms = @splat(60000) } }, .{});
            try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE operation_id=?1", .{later.operation_id});
            const exclude: ActiveOperationFilter = .{ .context = &later.operation_id, .containsFn = active, .maximum_exclusions = 1 };
            const excluded = Shape.snapshot(&storage);
            try std.testing.expect((try storage.tryAdmitNextModelRetry(exclude, .{}, &due)) == null);
            try report(case, &storage, "active-peer", excluded);
            const ready = Shape.snapshot(&storage);
            const admitted = (try storage.tryAdmitNextModelRetry(.empty(), .{}, &due)).?.permit.binding;
            try report(case, &storage, "ready-peer", ready);
            try std.testing.expectEqual(later.operation_id, admitted.operation_id);
            try std.testing.expectEqual(later.turn_id, admitted.turn_id);
            try std.testing.expectEqual(@as(u64, 2), admitted.attempt_ordinal);
            try std.testing.expectEqual(@as(u64, held), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE resolution_code IS NULL AND attempt_ordinal=1 AND retry_due_at_ms=1 AND reasoning_effort='persistent'", .{}));
        }
    }.run);
}
