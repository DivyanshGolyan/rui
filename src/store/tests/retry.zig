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
            try std.testing.expectEqual(@as(u64, 40_500), try store_testing.queryU64(&storage, "SELECT retry_due_at_ms FROM model_call WHERE retry_due_at_ms IS NOT NULL", .{}));
            const rounds = storage.testing_content_work.rounds;
            try std.testing.expect((try storage.tryAdmitNextModelRetry(ActiveOperationFilter.empty(), .{}, &scheduled)) == null);
            try std.testing.expectEqual(@as(?u64, 40_500), scheduled);
            try std.testing.expectEqual(rounds + @intFromBool(case.engine == .sqlite), storage.testing_content_work.rounds);
        }
    }.run);
}

test "failure facts fold the winning 401 claim and its retry exactly once" {
    const api = @import("../../diagnostic_read.zig");
    const model = @import("../domain/model_settlement.zig");
    const Evidence = @import("../../diagnostic.zig").Evidence;
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "facts-config");
            try submitTestMessage(&storage, &tmp, "facts-input", "facts-message", session.slice(), "retry");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const subject: api.Subject = .{ .model = .{ .operation = binding.operation_id, .attempt = binding.attempt_ordinal } };
            var request: api.Request = .{ .selector = .{ .one = subject } };
            try request.session.set(session.slice());
            var page: api.Page = undefined;
            const claim: Evidence = .{ .primary = .{ .cause = .{ .http = 401 }, .effect = .answered } };
            try std.testing.expect(!try storage.claimModelAuthRefreshObserved(binding, .{}));
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(0, page.count);
            try std.testing.expect(try storage.claimModelAuthRefreshObserved(binding, claim));
            try std.testing.expect(!try storage.claimModelAuthRefreshObserved(binding, claim));
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(1, page.count);
            try std.testing.expect(page.rows[0].claimed and !page.rows[0].settled);
            try std.testing.expectEqualDeep(claim, page.rows[0].evidence.?);
            const legacy: model.ModelFailure = .{ .uncorrelated = "provider_http_401" };
            const failure = legacy.withEvidence(.{
                .primary = .{ .cause = .interrupted, .effect = .possible },
                .renewal = .{ .effect = .answered },
            });
            try storage.settleModelAttemptFailure(binding, failure, .refreshed, .{});
            try std.testing.expectError(error.StaleAttemptBinding, storage.settleModelAttemptFailure(binding, failure, .refreshed, .{}));
            request.selector = .{ .list = null };
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(1, page.count);
            const row = page.rows[0];
            try std.testing.expect(row.claimed and row.settled);
            try std.testing.expectEqualDeep(subject, row.subject);
            try std.testing.expectEqualDeep(claim.primary, row.evidence.?.primary);
            try std.testing.expectEqual(.answered, row.evidence.?.renewal.?.effect);
            try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT retry_due_at_ms FROM model_call", .{}), row.retry_due_ms.?);
            try std.testing.expectEqual(2, try store_testing.queryU64(&storage, "SELECT count(*) FROM failure_fact", .{}));
            try store_testing.exec(&storage, "UPDATE failure_fact SET retry_due_at_ms=1 WHERE edge=1", .{});
            try std.testing.expectError(error.SessionDamaged, storage.readDiagnostics(&request, &page));

            const unsettled = try configureTestSession(&storage, "facts-unsettled-config");
            try submitTestMessage(&storage, &tmp, "unsettled-input", "unsettled-message", unsettled.slice(), "retry");
            const open = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expect(try storage.claimModelAuthRefreshObserved(open, claim));
            try store_testing.exec(&storage, "UPDATE failure_fact SET retry_due_at_ms=1 WHERE edge=1", .{});
            try request.session.set(unsettled.slice());
            try std.testing.expectError(error.SessionDamaged, storage.readDiagnostics(&request, &page));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "failure facts seek through action edges, missing owners and stale session incarnations" {
    const api = @import("../../diagnostic_read.zig");
    const shared = @import("../tests.zig");
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared.configureTestSessionAsk(&storage, "facts-action-config");
            const other = try configureTestSession(&storage, "facts-other");
            try submitTestMessage(&storage, &tmp, "facts-action-input", "facts-action-message", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try shared.settleTwoActionsForTesting(&storage, &tmp, binding, "facts-action-metadata");
            const id = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation", .{});
            const evidence: @import("../../diagnostic.zig").Evidence = .{ .primary = .{ .cause = .interrupted, .effect = .possible } };
            const payload = store_testing.Blob{ .bytes = &evidence.encode() };
            const insert = "INSERT INTO failure_fact(session_ref,session_created_seq,owner_kind,owner_id,occurrence,edge,observed_at,facts_v1) ";
            try store_testing.exec(&storage, insert ++
                "WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<16) " ++
                "SELECT session_ref,created_seq,2,?1,value,1,100,?2 FROM session CROSS JOIN sequence WHERE session_ref=?3", .{ id, payload, session.slice() });
            try store_testing.exec(&storage, insert ++ "SELECT session_ref,created_seq,2,?1,16,2,101,zeroblob(64) FROM session WHERE session_ref=?2", .{ id, session.slice() });
            try store_testing.exec(&storage, insert ++ "SELECT session_ref,created_seq+1,2,?1,16,3,102,?2 FROM session WHERE session_ref=?3", .{ id, payload, session.slice() });
            try store_testing.exec(&storage, insert ++ "SELECT session_ref,created_seq,2,?1,1,1,103,?2 FROM session WHERE session_ref=?3", .{ id, payload, other.slice() });
            var request: api.Request = .{};
            try request.session.set(session.slice());
            var page: api.Page = undefined;
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(api.Page.capacity, page.count);
            for (page.rows, 1..) |row, occurrence| {
                try std.testing.expectEqual(occurrence, row.subject.action.occurrence);
                try std.testing.expectEqual(.attempted, row.subject.action.edge);
                try std.testing.expectEqualDeep(evidence, row.evidence.?);
            }
            const cursor = page.next.?;
            request.selector = .{ .list = cursor };
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(1, page.count);
            try std.testing.expect(page.next == null);
            try std.testing.expectEqual(.unattempted, page.rows[0].subject.action.edge);
            try std.testing.expect(page.rows[0].evidence == null);
            request.selector = .{ .one = cursor.after };
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(1, page.count);
            try std.testing.expectEqualDeep(cursor.after, page.rows[0].subject);
            try request.session.set(other.slice());
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(0, page.count);
            request.selector = .{ .list = null };
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(0, page.count);
            request.selector = .{ .list = cursor };
            try std.testing.expectError(error.InvalidCursor, storage.readDiagnostics(&request, &page));
            try request.session.set(session.slice());
            request.selector.list.?.created_seq += 1;
            try std.testing.expectError(error.InvalidCursor, storage.readDiagnostics(&request, &page));
            request.selector = .{ .one = cursor.after };
            try store_testing.exec(&storage, "UPDATE failure_fact SET retry_due_at_ms=1 WHERE owner_kind=2", .{});
            try std.testing.expectError(error.SessionDamaged, storage.readDiagnostics(&request, &page));
        }
    }.run);
}

test "restart honors a queued Stop and skips a model active during discovery" {
    const shared = @import("../tests.zig");
    try store_testing.forEachEngine(struct {
        fn contains(context: *const anyopaque, operation_id: u64) bool {
            const expected: *const u64 = @ptrCast(@alignCast(context));
            return operation_id == expected.*;
        }

        fn run(case: *store_testing.Case) !void {
            const Unit = @import("../lane_unit.zig").Unit;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var attempts: [2]store_core.AttemptBinding = undefined;
            inline for (.{ "stopped", "active" }, &attempts) |name, *attempt| {
                const session = try configureTestSession(&storage, name ++ "-config");
                try submitTestMessage(&storage, &tmp, name, name, session.slice(), "retry");
                attempt.* = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                for (1..retry_policy.maximum_attempts) |_| attempt.* = (try shared.admitRetryForTesting(&storage)).?.permit.binding;
                try std.testing.expectEqualStrings(session.slice(), &attempt.session);
            }
            const stopped, const active = attempts;
            {
                var wake = try @import("../../DispatchWake.zig").init();
                defer wake.deinit();
                var unit: Unit = .{ .lane = storage.bind() };
                unit.attach(wake.sender());
                defer unit.detach();
                defer unit.stop();
                var stop: store_testing.LaneStop = .{};
                try stop.enqueue(unit.lane, &stopped.session);
                const running: ActiveOperationFilter = .{ .context = &active.operation_id, .containsFn = contains, .maximum_exclusions = 1 };
                while (unit.discovering()) {
                    try std.testing.expect(try unit.submit(.{ .recover = .{ .actions = .empty(), .models = running } }));
                    unit.settleForTesting();
                    _ = try unit.completion().recovery;
                }
                const recheck: Unit.Request = .{ .recover = .{ .actions = .empty(), .models = .empty() } };
                try std.testing.expect(!try unit.submit(recheck));
                try std.testing.expect(unit.receive(false));
                unit.settleForTesting();
                try stop.job.loan.wait(std.testing.io);
                try std.testing.expect(stop.job.reply == .accepted);
                try std.testing.expectEqual(stopped.operation_id, stop.job.reply.accepted.interrupted_operation_id.?);
                try std.testing.expect(try unit.submit(recheck));
                unit.settleForTesting();
                try std.testing.expect(!try unit.completion().recovery);
                try std.testing.expect(!try unit.submit(recheck));
            }
            try shared.expectActivityOutcome(&storage, &stopped.session, stopped, .stopped, "cancelled");
            const pending = (try store_testing.observeCommandForTesting(&storage, "active")).kind.message.?.queue.?;
            try std.testing.expect(pending.state == .processing);
            try std.testing.expectEqualDeep(active, pending.state.processing);

            try store_testing.recoverOnRestart(&storage);
            const exhausted = (try store_testing.observeCommandForTesting(&storage, "active")).kind.message.?.queue.?;
            try std.testing.expect(exhausted.state == .failed);
            try std.testing.expectEqualStrings("retry_exhausted", exhausted.state.failed.code.slice());
            try shared.expectActivityOutcome(&storage, &active.session, active, .provider_unavailable, "retry_exhausted");
        }
    }.run);
}

test "failure facts mark only displaced model attempts and close without a fifth attempt" {
    const api = @import("../../diagnostic_read.zig");
    const shared = @import("../tests.zig");
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "lost-config");
            try submitTestMessage(&storage, &tmp, "lost-input", "lost-message", session.slice(), "lost");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var request: api.Request = .{};
            try request.session.set(session.slice());
            var page: api.Page = undefined;
            try std.testing.expect(try storage.claimModelAuthRefresh(binding));
            for (1..retry_policy.maximum_attempts) |attempt| {
                const replacement = (try shared.admitRetryForTesting(&storage)).?.permit.binding;
                try std.testing.expectEqual(attempt + 1, replacement.attempt_ordinal);
                try storage.readDiagnostics(&request, &page);
                try std.testing.expectEqual(attempt, page.count);
            }
            try std.testing.expect(try storage.recoverOneExhaustedModelAttempt(ActiveOperationFilter.empty()));
            try std.testing.expect(!try storage.recoverOneExhaustedModelAttempt(ActiveOperationFilter.empty()));
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(retry_policy.maximum_attempts, page.count);
            for (page.rows[0..page.count], 1..) |row, ordinal| {
                try std.testing.expectEqual(binding.operation_id, row.subject.model.operation);
                try std.testing.expectEqual(ordinal, row.subject.model.attempt);
                try std.testing.expect(row.settled);
                try std.testing.expectEqual(ordinal == 1, row.claimed);
                const evidence = row.evidence.?;
                if (row.claimed) {
                    try std.testing.expectEqual(401, evidence.primary.cause.http);
                    try std.testing.expectEqual(.answered, evidence.primary.effect);
                    try std.testing.expect(evidence.renewal.?.cause == .interrupted);
                    try std.testing.expectEqual(.possible, evidence.renewal.?.effect);
                } else {
                    try std.testing.expect(evidence.primary.cause == .interrupted);
                    try std.testing.expectEqual(.possible, evidence.primary.effect);
                    try std.testing.expect(evidence.renewal == null);
                }
                try std.testing.expect(row.retry_due_ms == null);
            }
            const first = page.rows[0];
            request.selector = .{ .one = first.subject };
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqualDeep(first, page.rows[0]);
            request.selector = .{ .list = null };
            try store_testing.exec(&storage, "UPDATE failure_fact SET retry_due_at_ms=1 WHERE occurrence=?1", .{retry_policy.maximum_attempts});
            try std.testing.expectError(error.SessionDamaged, storage.readDiagnostics(&request, &page));
            try store_testing.exec(&storage, "UPDATE failure_fact SET retry_due_at_ms=NULL,edge=3 WHERE occurrence=?1", .{retry_policy.maximum_attempts});
            try std.testing.expectError(error.SessionDamaged, storage.readDiagnostics(&request, &page));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "only the final model attempt exposes its public decoder diagnostic" {
    const api = @import("../../diagnostic_read.zig");
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "decoder-config");
            try submitTestMessage(&storage, &tmp, "decoder-input", "decoder-message", session.slice(), "retry");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const last = (try @import("../tests.zig").admitRetryForTesting(&storage)).?.permit.binding;
            var buffer: [512]u8 = undefined;
            const rejection: @import("../../output_decode.zig").Rejection = .{ .stage = .event, .byte_offset = 17 };
            const evidence: @import("../../diagnostic.zig").Evidence = .{ .primary = .{ .cause = .{ .provider = .malformed_output }, .status = 200, .effect = .answered }, .capture = .disabled };
            try storage.settleModelAttemptFailure(last, .{ .rejected = .{
                .code = "malformed_provider_output",
                .diagnostic = rejection.format(error.MissingProviderField, &buffer),
                .request_id = .{},
                .report = .ofMessage("PRIVATE"),
                .evidence = evidence,
            } }, .ordinary, .{});
            try store_testing.exec(&storage, "UPDATE failure_fact SET facts_v1=?1 WHERE occurrence=1", .{store_testing.Blob{ .bytes = &evidence.encode() }});
            var request: api.Request = .{};
            try request.session.set(session.slice());
            var page: api.Page = undefined;
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(2, page.count);
            try std.testing.expectEqual(first.attempt_ordinal, page.rows[0].subject.model.attempt);
            try std.testing.expectEqualDeep(page.rows[1].evidence, page.rows[0].evidence);
            try std.testing.expect(page.rows[0].decoder_reason == null);
            try std.testing.expectEqual(api.DecoderReason.MissingProviderField, page.rows[1].decoder_reason.?);
            request.selector = .{ .one = page.rows[1].subject };
            try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=(SELECT resolution_content_id FROM model_call WHERE operation_id=?1)", .{last.operation_id});
            try storage.readDiagnostics(&request, &page);
            try std.testing.expect(page.rows[0].decoder_reason == null);
            const activity = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.turn_ended) });
            try std.testing.expect(activity.items[0].value.turn_ended.diagnostic.?.decoder_reason == null);
        }
    }.run);
}

test "a due retry whose call contradicts itself is left out, and another chat's retry starts" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .lanes = 1 });
            defer storage.close() catch {};
            const damage: [:0]const u8 = "UPDATE model_call SET resolved_at=1 WHERE operation_id<>?1";
            if (store_testing.refusesDamage(&storage, damage)) return;
            var last: @import("../../attempt.zig").AttemptBinding = undefined;
            inline for (.{ "damaged", "healthy" }) |name| {
                const session = try configureTestSession(&storage, name);
                try submitTestMessage(&storage, &tmp, name ++ "-input", name ++ "-message", session.slice(), "retry");
                last = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(last, .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = .{ .waits_ms = retry_policy.default_waits_ms } }, .{});
                if (std.mem.eql(u8, name, "damaged")) try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE operation_id=?1", .{last.operation_id});
            }
            storage.testing_oracles = false;
            try store_testing.handDelete(&storage, damage, .{last.operation_id});
            const lane = &storage.lanes()[0];
            lane.ready.distrust();
            var wake = try @import("../../DispatchWake.zig").init();
            defer wake.deinit();
            var unit: @import("../lane_unit.zig").Unit = .{ .lane = lane };
            unit.attach(wake.sender());
            defer {
                unit.stop();
                unit.detach();
            }
            var admitted: usize = 0;
            for (0..16) |_| {
                if (!lane.currentForTesting()) {
                    _ = try unit.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(1, true) } });
                    while (!unit.advance()) unit.awaitForTesting();
                    try unit.completion().survey;
                }
                const reach = unit.retryReach(std.math.maxInt(i64), false) orelse break;
                if (!try unit.submit(.{ .retry = .{ .now_ms = std.math.maxInt(i64), .reach = reach, .active = .empty(), .faults = .{} } })) break;
                while (!unit.advance()) unit.awaitForTesting();
                const completed = unit.completion().admission;
                _ = try completed.result;
                for (completed.saved) |answer| {
                    try std.testing.expectEqual(last.operation_id, answer.permit.binding.operation_id);
                    lane.finishAttempt(.of(answer.permit.binding), null);
                    admitted += 1;
                }
            } else return error.DispatchNeverSettled;
            try std.testing.expectEqual(retry_policy.maximum_attempts - 1, admitted);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a due retry starts behind any number of damaged ones, and damaged ones alone start nothing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]u8{ 17, 2 }, [_]bool{ true, false }) |damaged, healthy| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .lanes = 1 });
                defer storage.close() catch {};
                const damage: [:0]const u8 = "UPDATE model_call SET resolved_at=1 WHERE operation_id<=?1";
                if (store_testing.refusesDamage(&storage, damage)) return;
                var last_damaged: u64 = 0;
                for (1..@as(u64, damaged) + 1 + @intFromBool(healthy)) |due| {
                    var name: [32]u8 = undefined;
                    const key = try std.fmt.bufPrint(&name, "retry-{d}", .{due});
                    const session = try configureTestSession(&storage, key["re".len..]);
                    try submitTestMessage(&storage, &tmp, key, key, session.slice(), "retry");
                    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = .{ .waits_ms = retry_policy.default_waits_ms } }, .{});
                    try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=?1 WHERE operation_id=?2", .{ due, binding.operation_id });
                    if (due <= damaged) last_damaged = binding.operation_id;
                }
                storage.testing_oracles = false;
                try store_testing.handDelete(&storage, damage, .{last_damaged});
                const answer = try storage.tryAdmitNextModelRetry(.empty(), .{}, null);
                if (healthy) try std.testing.expect(answer.?.permit.binding.operation_id > last_damaged) else try std.testing.expect(answer == null);
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "exhausted retry recovery skips a damaged Session and ends another Session's call" {
    const shared = @import("../tests.zig");
    const Oracle = @import("../domain/session_facts.zig").HeadOracle;
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            inline for (.{
                "UPDATE session SET provider='' WHERE session_ref=?1",
                "UPDATE session_state SET detail='invalid' WHERE session_ref=?1",
                "UPDATE session_state SET open_turn_id=NULL,open_operation_id=NULL WHERE session_ref=?1",
                "UPDATE model_call SET turn_id=0 WHERE session_ref=?1",
                "DELETE FROM session WHERE session_ref=?1",
                "DELETE FROM turn WHERE session_ref=?1",
            }) |damage| try check(case, damage);
        }

        fn check(case: *store_testing.Case, comptime damage: [:0]const u8) !void {
            errdefer std.debug.print("damage: {s}\n", .{damage});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (store_testing.refusesDamage(&storage, damage)) return;
            var sessions: [2]@import("../../change_ring.zig").Id = undefined;
            const lanes: u8 = @intCast(storage.lanes().len);
            inline for (.{ "damaged", "healthy" }, .{ 0, lanes - 1 }, &sessions) |name, home, *id| {
                const session = try store_testing.configureTestSessionHomedOn(&storage, home, lanes, name);
                id.* = session.slice()[0..id.len].*;
                try submitTestMessage(&storage, &tmp, name ++ "-input", name ++ "-message", id, "lost");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expect(try storage.claimModelAuthRefresh(binding));
                for (1..retry_policy.maximum_attempts) |_| _ = (try shared.admitRetryForTesting(&storage)).?;
            }
            Oracle.damaged = sessions[0];
            defer Oracle.damaged = null;
            try store_testing.handDelete(&storage, damage, .{&sessions[0]});
            try std.testing.expect(try storage.recoverOneExhaustedModelAttempt(ActiveOperationFilter.empty()));
            try std.testing.expect(!try storage.recoverOneExhaustedModelAttempt(ActiveOperationFilter.empty()));
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE session_ref=?1 AND resolution_code='retry_exhausted'", .{&sessions[1]}));
        }
    }.run);
}
