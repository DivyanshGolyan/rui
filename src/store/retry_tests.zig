const std = @import("std");
const protocol = @import("../protocol.zig");
const wire_request = @import("../wire_request.zig");
const store_core = @import("Store.zig");
const testing = @import("testing.zig");
const fixtures = @import("tests.zig");

fn expectRejection(storage: *store_core.Store, request: *const protocol.SessionRetryCommand, code: protocol.SessionRetryRejection, replayed: bool) !void {
    const reply = storage.retrySession(request, .{});
    try std.testing.expect(reply == .rejected);
    try std.testing.expectEqual(code, reply.rejected.code);
    try std.testing.expectEqual(replayed, reply.rejected.replayed);
}

test "Session retry replays one receipt across competing commands and restart" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store_core.Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            const session = try testing.configureTestSession(&storage, "config");
            const prior_stop = try fixtures.completeSessionStop("prior-stop", session.slice());
            try std.testing.expect(storage.stopSession(&prior_stop, .{}) == .accepted);
            try testing.submitTestMessage(&storage, &tmp, "input", "original", session.slice(), "run");
            const failed = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var retry: protocol.SessionRetryCommand = .{ .session = session, .retry_offer = failed.turn_id };
            try retry.key.set("early");
            try expectRejection(&storage, &retry, .retry_unavailable, false);
            try storage.settleModelAttemptFailure(failed, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});
            const read = try store_core.activityPageForTesting(&storage, .{ .session = session });
            try std.testing.expectEqual(failed.turn_id, read.work.work.actions.retry_offer.?);
            try expectRejection(&storage, &retry, .retry_unavailable, true);
            try storage.close();
            opened = false;
            try testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = .{} });
            opened = true;
            const unavailable = try store_core.activityPageForTesting(&storage, .{ .session = session });
            try std.testing.expect(unavailable.work.work.actions.retry_offer == null);
            try retry.key.set("unserved");
            try expectRejection(&storage, &retry, .retry_unavailable, false);
            try storage.close();
            opened = false;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            try retry.key.set("winner");
            const accepted = storage.retrySession(&retry, .{});
            try std.testing.expect(accepted == .accepted);
            try std.testing.expectEqual(failed.turn_id, accepted.accepted.retry_offer);
            try std.testing.expect(!accepted.accepted.replayed);
            var other = retry;
            try other.key.set("loser");
            try expectRejection(&storage, &other, .retry_unavailable, false);
            try storage.close();
            opened = false;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expect(successor.turn_id != failed.turn_id);
            try storage.settleModelAttemptFailure(successor, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});
            const newest = try store_core.activityPageForTesting(&storage, .{ .session = session });
            try std.testing.expectEqual(successor.turn_id, newest.work.work.actions.retry_offer.?);
            const replay = storage.retrySession(&retry, .{});
            try std.testing.expect(replay == .accepted);
            try std.testing.expectEqual(failed.turn_id, replay.accepted.retry_offer);
            try std.testing.expect(replay.accepted.replayed);
            try expectRejection(&storage, &other, .retry_unavailable, true);
            const observed = try testing.observeCommandForTesting(&storage, "winner");
            try std.testing.expectEqual(failed.turn_id, observed.kind.session_retry.?.retry_offer);
            const original = try testing.observeCommandForTesting(&storage, "original");
            try std.testing.expect(original.requestState().? == .failed);
            try other.key.set("stale");
            try expectRejection(&storage, &other, .retry_unavailable, false);
            retry.retry_offer = successor.turn_id;
            try std.testing.expect(storage.retrySession(&retry, .{}) == .conflict);
            try retry.key.set("original");
            try std.testing.expect(storage.retrySession(&retry, .{}) == .conflict);
            try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM session_admission WHERE retry_turn_id IS NOT NULL", .{}));
        }
    }.run);
}

test "a configuration edit alone leaves a failed Session's retry offer usable" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: store_core.Store = undefined;
            try testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try testing.configureTestSession(&storage, "config-edit");
            try testing.submitTestMessage(&storage, &tmp, "edit-input", "edit-original", session.slice(), "run");
            const failed = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(failed, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});
            var edit: wire_request.ConfigureCommand = .{};
            try edit.key.set("edit-after-failure");
            try edit.session.set(session.slice());
            edit.configuration.label.state = .value;
            try edit.configuration.label.value.set("Edited after failure");
            try std.testing.expect(try storage.configure(&edit, .{}) == .accepted);
            const read = try store_core.activityPageForTesting(&storage, .{ .session = session });
            try std.testing.expectEqual(failed.turn_id, read.work.work.actions.retry_offer.?);
            var retry: protocol.SessionRetryCommand = .{ .session = session, .retry_offer = failed.turn_id };
            try retry.key.set("edit-retry");
            const accepted = storage.retrySession(&retry, .{});
            try std.testing.expect(accepted == .accepted);
            try std.testing.expectEqual(failed.turn_id, accepted.accepted.retry_offer);
            try std.testing.expect(!accepted.accepted.replayed);
        }
    }.run);
}

test "Session retry refuses an offer displaced by Message, Stop or Archive" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]enum { message, stop, archive }{ .message, .stop, .archive }) |before| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store_core.Store = undefined;
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try testing.configureTestSession(&storage, "make");
                try testing.submitTestMessage(&storage, &tmp, "input", "original", session.slice(), "run");
                const failed = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(failed, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});
                var retry: protocol.SessionRetryCommand = .{ .session = session, .retry_offer = failed.turn_id };
                try retry.key.set("stale");
                switch (before) {
                    .message => try testing.submitTestMessage(&storage, &tmp, "new", "new-work", session.slice(), "new work"),
                    .stop => {
                        const stop = try fixtures.completeSessionStop("stop", session.slice());
                        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    },
                    .archive => {
                        var archive: protocol.SessionArchiveCommand = .{ .session = session };
                        try archive.key.set("archive");
                        try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
                        archive.archived = false;
                        try archive.key.set("restore");
                        try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
                    },
                }
                const read = try store_core.activityPageForTesting(&storage, .{ .session = session });
                try std.testing.expect(read.work.work.actions.retry_offer == null);
                try expectRejection(&storage, &retry, .retry_unavailable, false);
            }
        }
    }.run);
}

test "Stop and Archive cover a Session retry on either side of dispatch" {
    try testing.forEachEngine(struct {
        fn run(case: *testing.Case) !void {
            for ([_]bool{ false, true }) |archive| for ([_]bool{ false, true }) |dispatched| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: store_core.Store = undefined;
                try testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try testing.configureTestSession(&storage, "make");
                try testing.submitTestMessage(&storage, &tmp, "input", "original", session.slice(), "run");
                const failed = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(failed, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});
                var retry: protocol.SessionRetryCommand = .{ .session = session, .retry_offer = failed.turn_id };
                try retry.key.set("retry");
                try std.testing.expect(storage.retrySession(&retry, .{}) == .accepted);
                const pending = try store_core.activityPageForTesting(&storage, .{ .session = session });
                try std.testing.expect(pending.work.work.state == .pending);
                try std.testing.expect(pending.work.work.actions.retry_offer == null);
                try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(session.slice())).pending_messages);
                const running = if (dispatched) (try storage.admitNextModelAttempt(.{})).?.permit.binding else null;
                const interrupted = if (archive) stopped: {
                    var control: protocol.SessionArchiveCommand = .{ .session = session };
                    try control.key.set("control");
                    const reply = storage.archiveSession(&control, .{});
                    try std.testing.expect(reply == .accepted);
                    break :stopped reply.accepted.interrupted_operation_id;
                } else stopped: {
                    const control = try fixtures.completeSessionStop("control", session.slice());
                    const reply = storage.stopSession(&control, .{});
                    try std.testing.expect(reply == .accepted);
                    try std.testing.expectEqual(if (running) |b| b.turn_id else null, reply.accepted.selection.selected_turn_id);
                    break :stopped reply.accepted.interrupted_operation_id;
                };
                try std.testing.expectEqual(if (running) |b| b.operation_id else null, interrupted);
                try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
                const after = try store_core.activityPageForTesting(&storage, .{ .session = session });
                try std.testing.expect(after.work.work.actions.retry_offer == null);
                if (!dispatched) try std.testing.expect(after.work.work.state == .stopped);
                const original = try testing.observeCommandForTesting(&storage, "original");
                try std.testing.expect(original.requestState().? == .failed);
                try std.testing.expect(storage.retrySession(&retry, .{}).accepted.replayed);
            };
        }
    }.run);
}
