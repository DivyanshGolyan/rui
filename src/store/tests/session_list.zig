const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const change_ring = @import("../../change_ring.zig");
const session_list = @import("../../session_list.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const reads_domain = @import("../domain/reads.zig");
const report_domain = @import("../domain/report.zig");
const session_list_read_domain = @import("../domain/session_list_read.zig");
const store_testing = @import("../testing.zig");
const TestingAnswerPart = store_testing.TestingAnswerPart;
const answerTestTurn = store_testing.answerTestTurn;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCall = shared_fixtures.TestingCall;
const TestingConfiguring = shared_fixtures.TestingConfiguring;
const TestingListReply = shared_fixtures.TestingListReply;
const TestingListing = shared_fixtures.TestingListing;
const TestingScript = shared_fixtures.TestingScript;
const RoundMeter = shared_fixtures.RoundMeter;
const TwinRounds = shared_fixtures.TwinRounds;
const round_budgets = shared_fixtures.round_budgets;
const pass_budgets = shared_fixtures.pass_budgets;
const completeSessionStop = shared_fixtures.completeSessionStop;
const configureTestSessionAsk = shared_fixtures.configureTestSessionAsk;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const testingIdLess = shared_fixtures.testingIdLess;
const testingListRow = shared_fixtures.testingListRow;
const testingSessionList = shared_fixtures.testingSessionList;
const testingSessionListReport = shared_fixtures.testingSessionListReport;
const testingSessionReport = shared_fixtures.testingSessionReport;

const CommitCounter = struct {
    count: usize = 0,
    fn notify(context: *anyopaque) void {
        const self: *CommitCounter = @ptrCast(@alignCast(context));
        _ = @atomicRmw(usize, &self.count, .Add, 1, .release);
    }
};

test "Session list pages accepted creation order with exact workspace, newest first" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var root: [protocol.max_store_bytes]u8 = undefined;
            const workspace = root[0..try tmp.dir.realPath(std.testing.io, &root)];
            var long_path: [3 * 241]u8 = undefined;
            @memset(&long_path, 'w');
            long_path[240] = '/';
            long_path[481] = '/';
            var nested = try tmp.dir.createDirPathOpen(std.testing.io, &long_path, .{});
            defer nested.close(std.testing.io);
            var other_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const other = other_buffer[0..try nested.realPath(std.testing.io, &other_buffer)];
            var used = std.atomic.Value(u64).init(0);
            var unrelated = try completeConfiguration("rejected-list", "", workspace, "model");
            try unrelated.configuration.workspace.value.set("relative");
            try std.testing.expect(try storage.configure(&unrelated, .{}) == .rejected);
            const empty = try testingSessionList(&storage, &tmp, .{}, &used, 1);
            defer std.testing.allocator.free(empty);
            var token: [protocol.SinceToken.max_bytes]u8 = undefined;
            const since = (protocol.SinceToken{ .instance = storage.instance, .generation = storage.commit_generation.load(.acquire) }).format(&token);
            var expected_empty: [256]u8 = undefined;
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_empty, "{{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"session_list\",\"sessions\":[],\"left_out\":[],\"delta\":\"full\",\"since\":\"{s}\",\"next\":null}}", .{since}), empty);
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));

            var ids: [10]protocol.Bounded(protocol.max_session_bytes) = undefined;
            for (&ids, 0..) |*id, index| {
                var key_buffer: [32]u8 = undefined;
                const key = try std.fmt.bufPrint(&key_buffer, "list-config-{d}", .{index});
                var config = try completeConfiguration(key, "", workspace, "model\nwith-control");
                if (index == 3) try config.configuration.workspace.value.set(other);
                const configured = try storage.configure(&config, .{});
                try std.testing.expect(configured == .accepted);
                id.* = configured.accepted.session;
                if (index == 8) {
                    var exactly_eight = protocol.ListSessions{};
                    exactly_eight.workspace = .{};
                    try exactly_eight.workspace.?.set(workspace);
                    const boundary = try testingSessionList(&storage, &tmp, exactly_eight, &used, 99);
                    defer std.testing.allocator.free(boundary);
                    var parsed_boundary = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, boundary, .{});
                    defer parsed_boundary.deinit();
                    try std.testing.expectEqual(@as(usize, 8), parsed_boundary.value.object.get("sessions").?.array.items.len);
                    try std.testing.expect(parsed_boundary.value.object.get("next").? == .null);
                }
            }
            var request = protocol.ListSessions{};
            try std.testing.expectError(error.InvalidCursor, storage.readSessionList(&.{ .before = std.math.maxInt(i64) + 1 }, @as(*TestingListReply, undefined), @as(*session_list_read_domain.Scratch, undefined)));
            request.workspace = .{};
            try request.workspace.?.set(workspace);
            const first = try testingSessionList(&storage, &tmp, request, &used, 2);
            defer std.testing.allocator.free(first);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, first, .{});
            defer parsed.deinit();
            const sessions = parsed.value.object.get("sessions").?.array.items;
            try std.testing.expectEqual(@as(usize, 8), sessions.len);
            const expected = [_][]const u8{ ids[9].slice(), ids[8].slice(), ids[7].slice(), ids[6].slice(), ids[5].slice(), ids[4].slice(), ids[2].slice(), ids[1].slice() };
            for (sessions, expected) |item, name| {
                try std.testing.expectEqualStrings(name, item.object.get("reference").?.string);
                try std.testing.expectEqualStrings(workspace, item.object.get("workspace").?.string);
                try std.testing.expectEqualStrings("model\nwith-control", item.object.get("model").?.string);
            }
            const next = parsed.value.object.get("next").?.object;
            request.before = try std.fmt.parseInt(u64, next.get("before").?.string, 10);
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
            var later = try completeConfiguration("list-later", "", workspace, "different");
            try std.testing.expect(try storage.configure(&later, .{}) == .accepted);
            const second = try testingSessionList(&storage, &tmp, request, &used, 3);
            defer std.testing.allocator.free(second);
            var final = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, second, .{});
            defer final.deinit();
            try std.testing.expectEqualStrings(ids[0].slice(), final.value.object.get("sessions").?.array.items[0].object.get("reference").?.string);
            try std.testing.expectEqual(@as(usize, 1), final.value.object.get("sessions").?.array.items.len);
            try std.testing.expect(final.value.object.get("next").? == .null);
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
            var exact = protocol.ListSessions{};
            exact.workspace = .{};
            try exact.workspace.?.set(other);
            const filtered = try testingSessionList(&storage, &tmp, exact, &used, 4);
            defer std.testing.allocator.free(filtered);
            var filtered_json = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, filtered, .{});
            defer filtered_json.deinit();
            const one = filtered_json.value.object.get("sessions").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), one.len);
            try std.testing.expectEqualStrings(ids[3].slice(), one[0].object.get("reference").?.string);
            try std.testing.expectEqualStrings(other, one[0].object.get("workspace").?.string);
            var scratch_path: [protocol.max_store_bytes]u8 = undefined;
            const scratch_length = try tmp.dir.realPath(std.testing.io, &scratch_path);
            var held = try testingSessionListReport(&storage, &.{}, scratch_path[0..scratch_length], .{ .used = &used, .limit = 1024 * 1024 }, 5);
            try std.testing.expect(used.load(.acquire) > 0);
            var concurrent = try completeConfiguration("list-concurrent", "", workspace, "model");
            try std.testing.expect(try storage.configure(&concurrent, .{}) == .accepted);
            held.deinit();
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
            try std.testing.expectError(error.ReportScratchExhausted, testingSessionListReport(&storage, &.{}, scratch_path[0..scratch_length], .{ .used = &used, .limit = 16 }, 6));
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "retry crossings publish the deadline of every chat the list can show, also one that lost its Session state" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const missing = try configureTestSession(&storage, "missing");
            const healthy = try configureTestSession(&storage, "healthy");
            for ([_][]const u8{ missing.slice(), healthy.slice() }, 1..) |session, due| {
                try submitTestMessage(&storage, &tmp, session, session, session, "retry");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "retry" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
                try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=?1 WHERE operation_id=?2", .{ due, binding.operation_id });
            }
            try store_testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{missing.slice()});
            const baseline = try storage.publishRetryCrossings(0, 0);
            const first = try storage.publishRetryCrossings(0, 1);
            try std.testing.expectEqual(baseline + 1, first);
            const crossing = try storage.publishRetryCrossings(1, 2);
            try std.testing.expectEqual(first + 1, crossing);
        }
    }.run);
}

test "SUI-58 host_retry_work_version" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "deadline-config");
            try submitTestMessage(&storage, &tmp, "deadline-input", "deadline-message", session.slice(), "retry");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expect(!(try storage.dispatchWork(false, .{ .free_credit = .none, .mcp_open = false })).retry_waiting);
            const Clock = struct {
                fn before(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
                    return .{ .nanoseconds = 31_000_000_000 };
                }
                fn after(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
                    return .{ .nanoseconds = 91_001_000_000 };
                }
                fn random(_: ?*anyopaque, bytes: []u8) void {
                    @memset(bytes, 0);
                }
            };
            var before = std.testing.io.vtable.*;
            before.now = Clock.before;
            before.random = Clock.random;
            var after = before;
            after.now = Clock.after;
            storage.io.vtable = &before;
            defer storage.io = std.testing.io;
            try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
            for ([_]@FieldType(@import("../domain/action.zig").Capacity, "free_credit"){ .none, .one }) |credit| {
                try std.testing.expect((try storage.dispatchWork(false, .{ .free_credit = credit, .mcp_open = false })).retry_waiting);
            }
            const due = try store_testing.queryU64(&storage, "SELECT retry_due_at_ms FROM model_call WHERE resolution_code IS NULL", .{});
            try std.testing.expectEqual(@as(u64, 91_001), due);
            const full = try TestingListing.read(&storage, &tmp, .{});
            var before_row = try testingListRow(&storage, &tmp, session.slice());
            defer before_row.deinit();
            try std.testing.expectEqualStrings("retrying", before_row.get(&.{ "work", "state", "kind" }).string);
            var commits: CommitCounter = .{};
            var counted: store_core.CommitSubscriber = .{ .context = &commits, .notify = CommitCounter.notify };
            storage.commitSubscriber().store(&counted, .release);
            defer storage.commitSubscriber().store(null, .release);
            const baseline = try storage.publishRetryCrossings(31_000, due - 1);
            try std.testing.expectEqual(full.since.generation, baseline);
            storage.io.vtable = &after;
            try std.testing.expectEqual(@as(usize, 0), commits.count);
            const crossing = try storage.publishRetryCrossings(due - 1, due);
            try std.testing.expectEqual(@as(usize, 0), commits.count);
            try std.testing.expectEqual(baseline + 1, crossing);
            try storage.settle();
            const delta = try TestingListing.read(&storage, &tmp, .{ .since = full.since });
            try std.testing.expectEqual(@as(usize, 1), commits.count);
            try std.testing.expectEqual(protocol.ListDelta.changed, delta.delta);
            try delta.expectReferences(&.{session.slice()[0..change_ring.id_bytes].*});
            var after_row = try testingListRow(&storage, &tmp, session.slice());
            defer after_row.deinit();
            try std.testing.expectEqualStrings("pending", after_row.get(&.{ "work", "state", "kind" }).string);
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            const activity = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(crossing, activity.work.read_version.generation);
            try std.testing.expect(activity.work.work.state == .pending);
            try std.testing.expectEqual(@import("../../session_work.zig").Standing.queued, @import("../../session_work.zig").standing(activity.work.work.state, activity.work.work.actions.decide != null));
            const unchanged = try storage.publishRetryCrossings(due, due + 1);
            try std.testing.expectEqual(crossing, unchanged);
            storage.io.vtable = &before;
            const reversed = try storage.publishRetryCrossings(due + 1, due - 1);
            try std.testing.expectEqual(unchanged + 1, reversed);
            const reverse_delta = try TestingListing.read(&storage, &tmp, .{ .since = delta.since });
            try reverse_delta.expectReferences(&.{session.slice()[0..change_ring.id_bytes].*});
            var reversed_row = try testingListRow(&storage, &tmp, session.slice());
            defer reversed_row.deinit();
            try std.testing.expectEqualStrings("retrying", reversed_row.get(&.{ "work", "state", "kind" }).string);
        }
    }.run);
}

test "a lane publishing a retry crossing proves it for line subscribers with no later write, also for a chat that lost its Session state" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Unit = @import("../lane_unit.zig").Unit;
            const Wake = @import("../../DispatchWake.zig");
            for ([_]bool{ false, true }) |damaged| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "crossing-config");
                try submitTestMessage(&storage, &tmp, "crossing-input", "crossing-message", session.slice(), "retry");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
                const due = try store_testing.queryU64(&storage, "SELECT retry_due_at_ms FROM model_call WHERE resolution_code IS NULL", .{});
                if (damaged) try store_testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{session.slice()});
                try storage.settle();
                var wake = try Wake.init();
                defer wake.deinit();
                var registration: Store.DispatchRegistration = undefined;
                storage.attachDispatch(&registration, storage.lanes(), wake.sender());
                defer storage.detachDispatch(&registration);
                var unit: Unit = .{ .lane = storage.bindTo(&binding.session) };
                unit.attach(wake.sender());
                defer {
                    unit.stop();
                    while (!unit.idle() and !unit.advance()) unit.awaitForTesting();
                    unit.detach();
                }
                var commits: CommitCounter = .{};
                var counted: store_core.CommitSubscriber = .{ .context = &commits, .notify = CommitCounter.notify };
                storage.commitSubscriber().store(&counted, .release);
                defer storage.commitSubscriber().store(null, .release);
                const Due = struct {
                    fn publish(lane_unit: *Unit, times: *Unit.Crossings, now: u64) !void {
                        if (!lane_unit.lane.currentForTesting()) {
                            try std.testing.expect(try lane_unit.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(2, true) } }));
                            while (!lane_unit.advance()) lane_unit.awaitForTesting();
                            try lane_unit.completion().survey;
                        }
                        try std.testing.expect(try lane_unit.publishDue(times, now));
                        while (!lane_unit.advance()) lane_unit.awaitForTesting();
                        try lane_unit.completion().survey;
                    }
                };
                const before = storage.commitGeneration();
                var clock: Unit.Crossings = .{};
                try Due.publish(&unit, &clock, due - 1);
                try std.testing.expectEqual(before, storage.commitGeneration());
                try std.testing.expect(!try unit.publishDue(&clock, due - 1));
                try Due.publish(&unit, &clock, due);
                try std.testing.expectEqual(before + 1, storage.commitGeneration());
                while (@atomicLoad(usize, &commits.count, .acquire) == 0) try std.Thread.yield();
                try std.testing.expectEqual(storage.commitGeneration(), storage.settledGeneration());
                try std.testing.expectEqual(@as(usize, 1), commits.count);
                for ([_]u64{ due - 1, due }, 2..) |now, published| {
                    try Due.publish(&unit, &clock, now);
                    try std.testing.expectEqual(before + published, storage.commitGeneration());
                }
                if (case.engine == .sqlite) {
                    storage.syncerForTesting().stop();
                    var fault: store_testing.TestingWalSyncFault = undefined;
                    try fault.arm(&storage);
                    defer fault.disarm();
                    try std.testing.expectError(error.StoreFenced, Due.publish(&unit, &clock, due - 1));
                    try std.testing.expectEqual(before + 4, storage.commitGeneration());
                    try std.testing.expectEqual(due - 1, clock.through);
                    try std.testing.expect(!clock.reading and unit.lost() and storage.isFenced());
                }
            }
        }
    }.run);
}

test "a Session at the highest creation sequence starts every full walk" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const older = try configureTestSession(&storage, "highest-older");
            const highest = try configureTestSession(&storage, "highest");
            try store_testing.exec(&storage, "UPDATE session SET created_seq=9223372036854775807 WHERE session_ref=?1", .{highest.slice()});
            try store_testing.exec(&storage, "UPDATE session_origin SET created_seq=9223372036854775807 WHERE birth_id=(SELECT birth_id FROM session WHERE session_ref=?1)", .{highest.slice()});
            var workspace: protocol.ListSessions = .{ .workspace = .{} };
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            try workspace.workspace.?.set(try store_testing.canonicalCwd(std.testing.io, &workspace_buffer));
            for ([_]protocol.ListSessions{ .{}, workspace }) |scope| {
                var request = scope;
                const all = try TestingListing.read(&storage, &tmp, request);
                try all.expectReferences(&.{ highest.slice()[0..protocol.session_id_bytes].*, older.slice()[0..protocol.session_id_bytes].* });
                request.before = std.math.maxInt(i64);
                const below = try TestingListing.read(&storage, &tmp, request);
                try below.expectReferences(&.{older.slice()[0..protocol.session_id_bytes].*});
            }
        }
    }.run);
}

test "a full walk lists newest first and leaves a Session created during it to the first page's since token" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var newest_first: [2 * protocol.session_list_page_size + 3]change_ring.Id = undefined;
            for (0..newest_first.len) |index| {
                var key: [32]u8 = undefined;
                const session = try configureTestSession(&storage, try std.fmt.bufPrint(&key, "walk-newest-{d}", .{index}));
                newest_first[newest_first.len - 1 - index] = session.slice()[0..protocol.session_id_bytes].*;
            }
            const first = try TestingListing.read(&storage, &tmp, .{});
            try first.expectReferences(newest_first[0..protocol.session_list_page_size]);
            const late = try configureTestSession(&storage, "walk-newest-late");
            var page = first;
            var seen: usize = page.count;
            while (page.next) |next| {
                page = try TestingListing.read(&storage, &tmp, next);
                try page.expectReferences(newest_first[seen..][0..@min(protocol.session_list_page_size, newest_first.len - seen)]);
                seen += page.count;
            }
            try std.testing.expectEqual(newest_first.len, seen);
            const changed = try TestingListing.read(&storage, &tmp, .{ .since = first.since });
            try std.testing.expectEqual(protocol.ListDelta.changed, changed.delta);
            try changed.expectReferences(&.{late.slice()[0..protocol.session_id_bytes].*});
        }
    }.run);
}

test "a since listing answers only the Sessions changed since its token, or everything" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var root: [protocol.max_store_bytes]u8 = undefined;
            const workspace = root[0..try tmp.dir.realPath(std.testing.io, &root)];
            var nested = try tmp.dir.createDirPathOpen(std.testing.io, "other", .{});
            defer nested.close(std.testing.io);
            var other_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const other = other_buffer[0..try nested.realPath(std.testing.io, &other_buffer)];
            var commands: u64 = 0;
            const Change = struct {
                fn configure(store: *Store, count: *u64, session: []const u8, place: []const u8) !change_ring.Id {
                    count.* += 1;
                    var key: [32]u8 = undefined;
                    var command = try completeConfiguration(try std.fmt.bufPrint(&key, "since-{d}", .{count.*}), session, place, "model");
                    command.configuration.label.state = .value;
                    try command.configuration.label.value.set(try std.fmt.bufPrint(&key, "Label {d}", .{count.*}));
                    const configured = try store.configure(&command, .{});
                    try std.testing.expect(configured == .accepted);
                    return configured.accepted.session.slice()[0..protocol.session_id_bytes].*;
                }
            };
            var ids: [12]change_ring.Id = undefined;
            for (&ids) |*id| id.* = try Change.configure(&storage, &commands, "", workspace);
            const elsewhere = try Change.configure(&storage, &commands, "", other);
            var scope: protocol.ListSessions = .{ .workspace = .{} };
            try scope.workspace.?.set(workspace);

            const full = try TestingListing.read(&storage, &tmp, scope);
            try std.testing.expectEqual(protocol.ListDelta.full, full.delta);
            try std.testing.expectEqualSlices(u8, &storage.instance, &full.since.instance);
            try std.testing.expectEqual(storage.commit_generation.load(.acquire), full.since.generation);
            try std.testing.expect(storage.notModified(full.since));
            var since = scope;
            since.since = full.since;
            try (try TestingListing.read(&storage, &tmp, since)).expectReferences(&.{});

            const changed_pair = [_]change_ring.Id{ ids[3], ids[10] };
            _ = try Change.configure(&storage, &commands, &ids[10], workspace);
            _ = try Change.configure(&storage, &commands, &ids[3], workspace);
            try std.testing.expect(!storage.notModified(full.since));
            var sorted_pair = changed_pair;
            std.mem.sort(change_ring.Id, &sorted_pair, {}, testingIdLess);
            const pair = try TestingListing.read(&storage, &tmp, since);
            try std.testing.expectEqual(protocol.ListDelta.changed, pair.delta);
            try pair.expectReferences(&sorted_pair);
            try std.testing.expectEqual(storage.commit_generation.load(.acquire), pair.since.generation);
            try std.testing.expect(storage.notModified(pair.since));
            var stranger = since;
            stranger.since.?.instance[0] ^= 1;
            stranger.since.?.generation = pair.since.generation;
            try std.testing.expect(!storage.notModified(stranger.since.?));
            try std.testing.expectEqual(protocol.ListDelta.full, (try TestingListing.read(&storage, &tmp, stranger)).delta);

            _ = try Change.configure(&storage, &commands, &elsewhere, other);
            since.since = pair.since;
            try (try TestingListing.read(&storage, &tmp, since)).expectReferences(&.{});
            try (try TestingListing.read(&storage, &tmp, .{ .since = pair.since })).expectReferences(&.{elsewhere});

            since.since = (try TestingListing.read(&storage, &tmp, since)).since;
            for (ids) |id| _ = try Change.configure(&storage, &commands, &id, workspace);
            var all = ids;
            std.mem.sort(change_ring.Id, &all, {}, testingIdLess);
            const first = try TestingListing.read(&storage, &tmp, since);
            try first.expectReferences(all[0..8]);
            try std.testing.expectEqual(first.since.generation, first.next.?.changed.?.through);
            _ = try Change.configure(&storage, &commands, &all[0], workspace);
            const rest = try TestingListing.read(&storage, &tmp, first.next.?);
            try std.testing.expectEqual(protocol.ListDelta.changed, rest.delta);
            try rest.expectReferences(all[8..]);
            try std.testing.expect(rest.next == null);
            try std.testing.expectEqual(first.since.generation, rest.since.generation);
            try std.testing.expect(storage.commitGeneration() > first.next.?.changed.?.through);
            since.since = rest.since;
            try (try TestingListing.read(&storage, &tmp, since)).expectReferences(&.{all[0]});

            {
                const changes = storage.lockChanges();
                defer storage.unlockChanges();
                changes.forget(storage.commit_generation.load(.acquire));
            }
            _ = try Change.configure(&storage, &commands, &ids[0], workspace);
            for ([_]protocol.ListSessions{ since, first.next.? }) |request| {
                const restarted = try TestingListing.read(&storage, &tmp, request);
                try std.testing.expectEqual(protocol.ListDelta.full, restarted.delta);
                try std.testing.expectEqual(@as(usize, 8), restarted.count);
                try std.testing.expect(restarted.next.?.since == null and restarted.next.?.before != 0);
                try std.testing.expectEqual(storage.commit_generation.load(.acquire), restarted.since.generation);
            }
            _ = try Change.configure(&storage, &commands, &ids[0], workspace);
            const before: protocol.SinceToken = .{ .instance = storage.instance, .generation = storage.commitGeneration() };
            const settled = try TestingListing.read(&storage, &tmp, scope);
            const now = settled.since;
            try std.testing.expect(now.generation >= before.generation);
            try std.testing.expect(!storage.notModified(before) or now.generation == before.generation);
            try std.testing.expect(storage.notModified(now));
            try std.testing.expectEqual(error.SqliteExecFailed, store_core.fence(&storage, error.SqliteExecFailed));
            try std.testing.expect(!storage.notModified(now));
        }
    }.run);
}

test "a Session creation that rolls back never reaches a since listing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "rollback-config");
            const since: protocol.SinceToken = .{ .instance = storage.instance, .generation = storage.commit_generation.load(.acquire) };
            {
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const create = try completeConfiguration("rollback-create", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
                const entry = try store_core.enterFixture(storage.testingLane(), .none);
                defer entry.release();
                var creating: TestingConfiguring(struct {}) = .{ .storage = &storage, .session = "", .configuration = &create.configuration };
                try TestingScript(@TypeOf(creating)).run(&entry, &creating);
            }
            try std.testing.expect(!storage.notModified(since));
            const listed = try TestingListing.read(&storage, &tmp, .{ .since = since });
            try std.testing.expectEqual(protocol.ListDelta.full, listed.delta);
            try listed.expectReferences(&.{session.slice()[0..protocol.session_id_bytes].*});
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "Session list capture and cursor storage stay page bounded as dormant Sessions grow" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var root: [protocol.max_store_bytes]u8 = undefined;
            const workspace = root[0..try tmp.dir.realPath(std.testing.io, &root)];
            var used = std.atomic.Value(u64).init(0);
            var first_fixed_length: usize = 0;
            for (0..1000) |i| {
                var key_buffer: [32]u8 = undefined;
                const key = try std.fmt.bufPrint(&key_buffer, "dormant-key-{d}", .{i});
                var config = try completeConfiguration(key, "", workspace, "model");
                const reply = try storage.configure(&config, .{});
                errdefer std.debug.print("dormant Session {d}: {any}\n", .{ i, reply });
                try std.testing.expect(reply == .accepted);
                if (i == 99 or i == 999) {
                    _ = storage.commit_generation.fetchAdd(if (i == 99) 900 else 100000, .release);
                    const bytes = try testingSessionList(&storage, &tmp, .{}, &used, i + 1);
                    defer std.testing.allocator.free(bytes);
                    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                    defer parsed.deinit();
                    const page = parsed.value.object;
                    try std.testing.expectEqual(@as(usize, protocol.session_list_page_size), page.get("sessions").?.array.items.len);
                    var variable_bytes = page.get("since").?.string.len + page.get("next").?.object.get("before").?.string.len;
                    for (page.get("sessions").?.array.items) |row| variable_bytes += row.object.get("read_version").?.string.len;
                    const fixed_bytes = bytes.len - variable_bytes;
                    if (i == 99) first_fixed_length = fixed_bytes else try std.testing.expectEqual(first_fixed_length, fixed_bytes);
                    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
                }
            }
        }
    }.run);
}

test "a list row and an Activity page serve the oldest awaiting approval through decisions, stops and failures" {
    try store_testing.forEachEngine(struct {
        fn expect(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, first_action: ?u64) !void {
            var listed = try testingListRow(storage, tmp, session);
            defer listed.deinit();
            if (first_action) |action| {
                try std.testing.expectEqual(action, try listed.number(&.{ "work", "first_action" }));
            } else try std.testing.expect(listed.get(&.{ "work", "first_action" }) == .null);
            var request: protocol.ActivityPage = .{};
            try request.session.set(session);
            var activity: protocol.ActivityFacts = undefined;
            try storage.activityPage(&request, &activity);
            try std.testing.expectEqual(first_action, activity.work.work.first_action);
        }

        fn ended(storage: *Store, session: []const u8) !u64 {
            return store_testing.queryU64(storage, "SELECT max(outcome_position) FROM turn WHERE session_ref=?1", .{session});
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "last-line-config");
            try expect(&storage, &tmp, session.slice(), null);

            const first = [_]TestingAnswerPart{.{ .encoded = "First answer\\nnot the preview", .decoded = "First answer\nnot the preview" }};
            try answerTestTurn(&storage, &tmp, session.slice(), "last-line-first", &first);
            const first_position = try ended(&storage, session.slice());
            try expect(&storage, &tmp, session.slice(), null);

            const second = [_]TestingAnswerPart{.{ .encoded = "Later answer", .decoded = "Later answer" }};
            try answerTestTurn(&storage, &tmp, session.slice(), "last-line-second", &second);
            const second_position = try ended(&storage, session.slice());
            try std.testing.expect(second_position > first_position);
            try expect(&storage, &tmp, session.slice(), null);

            try submitTestMessage(&storage, &tmp, "last-line-call-input", "last-line-call-key", session.slice(), "propose");
            const proposing = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try expect(&storage, &tmp, session.slice(), null);
            const calls = [_]TestingCall{
                .{ .item_id = "older", .name = "bash", .encoded_call_id = "older", .decoded_call_id = "older", .encoded_arguments = "{\\\"description\\\":\\\"Older approval\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Older approval\",\"cmd\":\"true\",\"timeout_ms\":null}" },
                .{ .item_id = "newer", .name = "bash", .encoded_call_id = "newer", .decoded_call_id = "newer", .encoded_arguments = "{\\\"description\\\":\\\"Newer approval\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Newer approval\",\"cmd\":\"true\",\"timeout_ms\":null}" },
                .{ .item_id = "newest", .name = "bash", .encoded_call_id = "newest", .decoded_call_id = "newest", .encoded_arguments = "{\\\"description\\\":\\\"Newest approval\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Newest approval\",\"cmd\":\"true\",\"timeout_ms\":null}" },
            };
            try settleCallsForTesting(&storage, &tmp, proposing, "last-line-calls", &calls);
            const oldest_position = try store_testing.queryU64(&storage, "SELECT min(approval_position) FROM action_operation WHERE session_ref=?1", .{session.slice()});
            const middle_position = try store_testing.queryU64(&storage, "SELECT approval_position FROM action_operation WHERE session_ref=?1 AND call_ordinal=1", .{session.slice()});
            const newest_position = try store_testing.queryU64(&storage, "SELECT max(approval_position) FROM action_operation WHERE session_ref=?1", .{session.slice()});
            const oldest_action = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation WHERE session_ref=?1", .{session.slice()});
            const middle_action = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE session_ref=?1 AND call_ordinal=1", .{session.slice()});
            const newest_action = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation WHERE session_ref=?1", .{session.slice()});
            try std.testing.expect(oldest_position > second_position and middle_position > oldest_position and newest_position > middle_position);
            try expect(&storage, &tmp, session.slice(), oldest_action);

            var allow: protocol.PermissionDecisionCommand = .{ .action_id = oldest_action, .decision = .allow_once };
            try allow.key.set("last-line-allow-older");
            try allow.session.set(session.slice());
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            try expect(&storage, &tmp, session.slice(), null);

            const running = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
            try std.testing.expectEqual(oldest_action, running.action_id);
            try expect(&storage, &tmp, session.slice(), null);
            try storage.acknowledgeAction(running, .{});
            try expect(&storage, &tmp, session.slice(), middle_action);
            {
                var mixed = try testingListRow(&storage, &tmp, session.slice());
                defer mixed.deinit();
                try std.testing.expectEqualStrings("tool", mixed.get(&.{ "work", "state", "kind" }).string);
                try std.testing.expectEqual(@as(u64, 1), try mixed.number(&.{ "work", "state", "running" }));
                try std.testing.expectEqual(@as(u64, 2), try mixed.number(&.{ "work", "state", "approvals" }));
            }

            var deny: protocol.PermissionDecisionCommand = .{ .action_id = middle_action, .decision = .deny };
            try deny.key.set("last-line-deny-middle");
            try deny.session.set(session.slice());
            try std.testing.expect(storage.decidePermission(&deny, .{}) == .accepted);
            try expect(&storage, &tmp, session.slice(), newest_action);

            allow.action_id = newest_action;
            try allow.key.set("last-line-allow-newest");
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            try expect(&storage, &tmp, session.slice(), null);
            _ = try storage.settleActionAttempt(running, .succeeded, "Bash succeeded.", .{});
            var stop = try completeSessionStop("last-line-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try expect(&storage, &tmp, session.slice(), null);

            try submitTestMessage(&storage, &tmp, "last-line-fail-input", "last-line-fail-key", session.slice(), "fail");
            const failing = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(failing, .{ .rejected = .{ .code = "provider_quota", .diagnostic = "", .request_id = .{}, .report = .ofMessage("Not an answer") } }, .ordinary, .{});
            try expect(&storage, &tmp, session.slice(), null);

            const active = try configureTestSession(&storage, "last-line-active-config");
            try submitTestMessage(&storage, &tmp, "last-line-active-input", "last-line-active-key", active.slice(), "first turn");
            _ = (try storage.admitNextModelAttempt(.{})).?;
            try expect(&storage, &tmp, active.slice(), null);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a list row carries its Session's Label, times, first Message, work and peers" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("row-create", "", workspace, "model-a");
            create.configuration.label.state = .value;
            try create.configuration.label.value.set("Review PR 412");
            const session = (try storage.configure(&create, .{})).accepted.session;
            const created_at = try store_testing.queryU64(&storage, "SELECT created_at FROM session", .{});
            {
                var listed = try testingListRow(&storage, &tmp, session.slice());
                defer listed.deinit();
                try std.testing.expect(listed.get(&.{"parent"}) == .null);
                try std.testing.expectEqualStrings("Review PR 412", listed.get(&.{"label"}).string);
                try std.testing.expectEqual(created_at, try listed.number(&.{"created_at"}));
                try std.testing.expectEqual(@as(u64, 1), try listed.number(&.{"revision"}));
                try std.testing.expectEqual(@as(u64, 0), try listed.number(&.{"end"}));
                try std.testing.expect(listed.get(&.{"first_message"}) == .null);
                try std.testing.expectEqualStrings("idle", listed.get(&.{ "work", "state", "kind" }).string);
                try std.testing.expectEqual(created_at, try listed.number(&.{ "work", "state", "since" }));
                try std.testing.expect(listed.get(&.{ "peers", "from_person_at" }) == .null);
            }
            try submitTestMessage(&storage, &tmp, "row-first", "row-first", session.slice(), "hello");
            try store_testing.exec(&storage, "UPDATE admission SET admitted_at=1000", .{});
            {
                var listed = try testingListRow(&storage, &tmp, session.slice());
                defer listed.deinit();
                try std.testing.expectEqual(@as(u64, 1), try listed.number(&.{"end"}));
                try std.testing.expectEqual(@as(u64, 1), try listed.number(&.{ "first_message", "position" }));
                try std.testing.expectEqual(@as(u64, 1000), try listed.number(&.{ "first_message", "admitted_at" }));
                try std.testing.expect(listed.get(&.{ "first_message", "sender" }) == .null);
                try std.testing.expectEqualStrings("5", listed.get(&.{ "first_message", "content", "bytes" }).string);
                const digest = std.fmt.bytesToHex(protocol.contentDigest("hello"), .lower);
                try std.testing.expectEqualStrings(&digest, listed.get(&.{ "first_message", "content", "sha256" }).string);
                try std.testing.expectEqualStrings("pending", listed.get(&.{ "work", "state", "kind" }).string);
                try std.testing.expectEqual(@as(u64, 1000), try listed.number(&.{ "peers", "from_person_at" }));
            }
            _ = (try storage.admitNextModelAttempt(.{})).?;
            try submitTestMessage(&storage, &tmp, "row-second", "row-second", session.slice(), "and then");
            const newest_admission = try store_testing.queryU64(&storage, "SELECT max(admission_id) FROM admission", .{});
            try store_testing.exec(&storage, "UPDATE admission SET admitted_at=2000 WHERE admission_id=?1", .{newest_admission});
            {
                var listed = try testingListRow(&storage, &tmp, session.slice());
                defer listed.deinit();
                try std.testing.expectEqual(@as(u64, 1000), try listed.number(&.{ "first_message", "admitted_at" }));
                try std.testing.expectEqualStrings("working", listed.get(&.{ "work", "state", "kind" }).string);
                try std.testing.expect(listed.get(&.{ "work", "turn" }) != .null and listed.get(&.{ "work", "operation" }) != .null);
                try std.testing.expectEqual(@as(u64, 2000), try listed.number(&.{ "peers", "from_person_at" }));
                try std.testing.expectEqual(try listed.number(&.{"end"}), try store_testing.queryU64(&storage, "SELECT next_position-1 FROM session_state", .{}));
            }
            const current = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
            defer std.testing.allocator.free(current);
            var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, current, .{});
            defer report.deinit();
            try std.testing.expectEqual(created_at, try std.fmt.parseInt(u64, report.value.object.get("session").?.object.get("created_at").?.string, 10));
            try std.testing.expectEqualStrings("2000", report.value.object.get("peers").?.object.get("from_person_at").?.string);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "SL-5: a list row's first Message, first approval are the owners' values, for every Session shape" {
    try store_testing.forEachEngine(struct {
        const Shape = enum { live_approval, stopped_approval, person_message, peer_message, bare };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Shape)) |shape| try check(case, shape);
        }

        fn check(case: *store_testing.Case, shape: Shape) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try setup(&storage, &tmp, shape);
            var listed = try testingListRow(&storage, &tmp, session.slice());
            defer listed.deinit();
            const report_bytes = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
            defer std.testing.allocator.free(report_bytes);
            var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, report_bytes, .{});
            defer report.deinit();
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            const page = try store_core.activityPageForTesting(&storage, request);

            const expect_first = shape != .bare;
            const expect_approval = shape == .live_approval;
            const report_first = report.value.object.get("first_message").?;
            const list_first = listed.get(&.{"first_message"});
            try std.testing.expectEqual(expect_first, report_first != .null);
            try expectSameFirst(list_first, report_first);

            const report_action = report.value.object.get("work").?.object.get("first_action").?;
            const list_action = listed.get(&.{ "work", "first_action" });
            try std.testing.expectEqual(expect_approval, report_action != .null);
            try expectSameText(list_action, report_action);
            const page_action: ?u64 = page.work.work.first_action;
            try std.testing.expectEqual(page_action, if (list_action == .null) null else try std.fmt.parseInt(u64, list_action.string, 10));
        }

        fn setup(storage: *Store, tmp: *std.testing.TmpDir, shape: Shape) !protocol.Bounded(protocol.max_session_bytes) {
            switch (shape) {
                .live_approval, .stopped_approval => {
                    const working = try configureTestSessionAsk(storage, "sl5-working");
                    try submitTestMessage(storage, tmp, "sl5-working-file", "sl5-working-message", working.slice(), "propose");
                    const proposing = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    const calls = [_]TestingCall{.{
                        .item_id = "sl5-awaiting",
                        .name = "bash",
                        .encoded_call_id = "sl5-awaiting",
                        .decoded_call_id = "sl5-awaiting",
                        .encoded_arguments = "{\\\"description\\\":\\\"Awaiting\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
                        .decoded_arguments = "{\"description\":\"Awaiting\",\"cmd\":\"true\",\"timeout_ms\":null}",
                    }};
                    try settleCallsForTesting(storage, tmp, proposing, "sl5-calls", &calls);
                    if (shape == .stopped_approval) {
                        var stop = try completeSessionStop("sl5-stop", working.slice());
                        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    }
                    return working;
                },
                .person_message => {
                    const person = try configureTestSession(storage, "sl5-person");
                    try submitTestMessage(storage, tmp, "sl5-person-file", "sl5-person-message", person.slice(), "from a person");
                    return person;
                },
                .peer_message => {
                    const peer = try configureTestSession(storage, "sl5-peer");
                    const receiver = try configureTestSession(storage, "sl5-receiver");
                    try submitTestMessage(storage, tmp, "sl5-peer-file", "sl5-peer-message", receiver.slice(), "from a peer");
                    try store_testing.exec(storage, "UPDATE admission SET source_kind=2,sender_session_ref=?1 WHERE session_ref=?2", .{ peer.slice(), receiver.slice() });
                    return receiver;
                },
                .bare => return configureTestSession(storage, "sl5-bare"),
            }
        }

        fn expectSameText(list: std.json.Value, report: std.json.Value) !void {
            if (report == .null) return std.testing.expect(list == .null);
            try std.testing.expectEqualStrings(report.string, list.string);
        }

        fn expectSameFirst(list: std.json.Value, report: std.json.Value) !void {
            if (report == .null) return std.testing.expect(list == .null);
            try std.testing.expect(list != .null);
            for ([_][]const u8{ "position", "admission", "admitted_at" }) |name|
                try expectSameText(list.object.get(name).?, report.object.get(name).?);
            const report_sender = report.object.get("sender") orelse .null;
            const list_sender = list.object.get("sender") orelse .null;
            if (report_sender == .null) return std.testing.expect(list_sender == .null);
            try std.testing.expect(list_sender != .null);
            try expectSameText(list_sender.object.get("session").?, report_sender.object.get("session").?);
        }
    }.run);
}

test "a page lists only the kinds it asks for, up to its limit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "kinds-config");
            for ([_][]const u8{ "one", "two", "three" }) |text| try submitTestMessage(&storage, &tmp, text, text, session.slice(), text);
            _ = (try storage.admitNextModelAttempt(.{})).?;
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            const all = try store_core.activityPageForTesting(&storage, request);
            var user_rows: usize = 0;
            for (all.items[0..all.count]) |item| user_rows += @intFromBool(item.value == .user);
            try std.testing.expect(user_rows > 0 and all.count == 3 + user_rows and !all.more);
            request.kinds = .initOne(.user);
            const users = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expect(users.count == user_rows and !users.more);
            for (users.items[0..users.count]) |item| try std.testing.expect(item.value == .user);
            request.kinds = .initMany(&.{ .admission, .user });
            request.limit = 2;
            const two = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expect(two.count == 2 and two.more);
            try std.testing.expectEqual(all.items[0].position, two.items[0].position);
            try std.testing.expectEqual(all.items[1].position, two.items[1].position);
            request.limit = 0;
            try std.testing.expectError(error.InvalidCursor, store_core.activityPageForTesting(&storage, request));
            request.limit = 1;
            request.kinds = .empty;
            try std.testing.expectError(error.InvalidCursor, store_core.activityPageForTesting(&storage, request));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

fn listRoundsForTesting(case: *store_testing.Case, count: usize) !u32 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
    inline for (0..protocol.session_list_page_size) |index| if (index < count) {
        const name = std.fmt.comptimePrint("list-rounds-{d}", .{index});
        const session = try configureTestSession(&storage, name);
        try answerTestTurn(&storage, &tmp, session.slice(), name ++ "-answer", &answer);
        try submitTestMessage(&storage, &tmp, name ++ "-queued-file", name ++ "-queued", session.slice(), "excluded");
        var stop = try completeSessionStop(name ++ "-stop", session.slice());
        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    };
    return readRoundsForTesting(&storage, &tmp, count);
}

fn readRoundsForTesting(storage: *Store, tmp: *std.testing.TmpDir, stopped: usize) !u32 {
    return readListRoundsForTesting(storage, tmp, stopped, &.{}, &.{});
}

fn readListRoundsForTesting(storage: *Store, tmp: *std.testing.TmpDir, stopped: usize, roots: []const []const u8, descendants: []const u64) !u32 {
    var root: [protocol.max_store_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &root);
    var used = std.atomic.Value(u64).init(0);
    var capture: report_domain.SessionReportCapture = .{ .io = std.testing.io, .writer = null, .budget = .{ .used = &used, .limit = 1024 * 1024 } };
    try capture.create(root[0..length], 1, false);
    defer capture.deinit();
    const entry = try store_core.enterFixture(storage.testingLane(), .none);
    defer entry.release();
    var a: reads_domain.ReadAccess = .open(&entry);
    defer a.deinit();
    const before = storage.testing_content_work.rounds;
    var scratch: session_list_read_domain.Scratch = .{};
    var reply: TestingListReply = .{ .capture = &capture };
    try session_list_read_domain.readSessionList(&a, &.{}, &scratch, &reply);
    const rounds = storage.testing_content_work.rounds - before;
    var report = try capture.seal();
    defer report.deinit();
    const bytes = try std.testing.allocator.alloc(u8, @intCast(report.length));
    defer std.testing.allocator.free(bytes);
    const read = try report.read(0, bytes);
    try std.testing.expectEqual(stopped, std.mem.count(u8, bytes[0..read], "\"kind\":\"stopped\""));
    if (roots.len != 0) {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes[0..read], .{});
        defer parsed.deinit();
        for (roots, descendants) |reference, count| {
            var found = false;
            for (parsed.value.object.get("sessions").?.array.items) |row| {
                if (!std.mem.eql(u8, row.object.get("reference").?.string, reference)) continue;
                try std.testing.expectEqual(count, try std.fmt.parseInt(u64, row.object.get("descendant_count").?.string, 10));
                found = true;
            }
            try std.testing.expect(found);
        }
    }
    return rounds;
}

test "a list page takes two rounds however many descendants its roots have" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]usize{ 0, 1, 2, 7, 16, 40 }) |count| try expectSame(try children(case, count, false), try children(case, count, true));
            try expectSame(try chain(case, 16, false), try chain(case, 16, true));
            try expectSame(try twoRoots(case, 20, false), try twoRoots(case, 20, true));
        }

        fn expectSame(unlinked: u32, linked: u32) !void {
            try std.testing.expectEqual(@as(u32, 2), unlinked);
            try std.testing.expectEqual(@as(u32, 2), linked);
        }

        fn link(storage: *Store, linked: bool, creator: []const u8, child: []const u8) !void {
            if (linked) try store_testing.exec(storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ creator, child });
        }

        fn children(case: *store_testing.Case, count: usize, linked: bool) !u32 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var name: [48]u8 = undefined;
            var members: [40]protocol.Bounded(protocol.max_session_bytes) = undefined;
            for (members[0..count], 0..) |*child, index| child.* = try configureTestSession(&storage, try std.fmt.bufPrint(&name, "descendant-rounds-{d}", .{index}));
            const root = try configureTestSession(&storage, "descendant-rounds-root");
            for (members[0..count]) |*child| try link(&storage, linked, root.slice(), child.slice());
            return readListRoundsForTesting(&storage, &tmp, 0, &.{root.slice()}, &.{if (linked) count else 0});
        }

        fn chain(case: *store_testing.Case, depth: usize, linked: bool) !u32 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var name: [48]u8 = undefined;
            var members: [40]protocol.Bounded(protocol.max_session_bytes) = undefined;
            for (members[0..depth], 0..) |*child, index| child.* = try configureTestSession(&storage, try std.fmt.bufPrint(&name, "descendant-chain-{d}", .{index}));
            const root = try configureTestSession(&storage, "descendant-chain-root");
            var creator = root;
            for (members[0..depth]) |child| {
                try link(&storage, linked, creator.slice(), child.slice());
                creator = child;
            }
            return readListRoundsForTesting(&storage, &tmp, 0, &.{root.slice()}, &.{if (linked) depth else 0});
        }

        fn twoRoots(case: *store_testing.Case, count: usize, linked: bool) !u32 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var name: [48]u8 = undefined;
            var members: [40]protocol.Bounded(protocol.max_session_bytes) = undefined;
            for (members[0 .. count * 2], 0..) |*child, index| child.* = try configureTestSession(&storage, try std.fmt.bufPrint(&name, "descendant-two-{d}", .{index}));
            const left = try configureTestSession(&storage, "descendant-two-left");
            const right = try configureTestSession(&storage, "descendant-two-right");
            for (members[0 .. count * 2], 0..) |*child, index| try link(&storage, linked, if (index % 2 == 0) left.slice() else right.slice(), child.slice());
            const expected: u64 = if (linked) count else 0;
            return readListRoundsForTesting(&storage, &tmp, 0, &.{ left.slice(), right.slice() }, &.{ expected, expected });
        }
    }.run);
}

test "a list page's rows share their rounds, so eight rows take as many as one" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try std.testing.expectEqual(@as(u32, 2), try listRoundsForTesting(case, 1));
            try std.testing.expectEqual(@as(u32, 2), try listRoundsForTesting(case, protocol.session_list_page_size));
        }
    }.run);
}

test "SL-9: a list page matches each row's work and settings to its own Session, for every page size and order" {
    try store_testing.forEachEngine(struct {
        const page = protocol.session_list_page_size;
        const kinds = [_][]const u8{ "idle", "finished", "stopped", "approval" };

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var refs: [page]change_ring.Id = undefined;
            inline for (0..page) |index| {
                const shape: shared_fixtures.TestingWorkShape = @fromBackingInt(@intCast(index % kinds.len));
                const session = try shape.make(&storage, &tmp, std.fmt.comptimePrint("sl9-{d}", .{index}));
                refs[index] = session.slice()[0..change_ring.id_bytes].*;
                try store_testing.exec(&storage, "UPDATE session SET label=?1 WHERE session_ref=?2", .{ @as([]const u8, std.fmt.comptimePrint("sl9-{d}", .{index})), session.slice() });
            }
            var by_ref: [page]usize = undefined;
            for (&by_ref, 0..) |*slot, index| slot.* = index;
            std.mem.sort(usize, &by_ref, @as(*const [page]change_ring.Id, &refs), struct {
                fn less(ids: *const [page]change_ring.Id, left: usize, right: usize) bool {
                    return std.mem.order(u8, &ids[left], &ids[right]) == .lt;
                }
            }.less);
            for (1..page + 1) |count| for ([_]enum { reversed, interleaved }{ .reversed, .interleaved }) |order| {
                errdefer std.debug.print("SL-9 failed for {d} rows in {t} order\n", .{ count, order });
                var shown: [page]usize = undefined;
                for (shown[0..count], 0..) |*slot, at| slot.* = switch (order) {
                    .reversed => by_ref[count - 1 - at],
                    .interleaved => by_ref[if (at < (count + 1) / 2) 2 * at else 2 * (at - (count + 1) / 2) + 1],
                };
                try expectPage(&storage, &tmp, &refs, shown[0..count]);
            };
        }

        fn expectPage(storage: *Store, tmp: *std.testing.TmpDir, refs: *const [page]change_ring.Id, shown: []const usize) !void {
            for (refs, 0..) |*ref, index| try store_testing.exec(storage, "UPDATE session SET created_seq=?1 WHERE session_ref=?2", .{ @as(u64, 3000 + index), ref });
            for (shown, 0..) |index, at| try store_testing.exec(storage, "UPDATE session SET created_seq=?1 WHERE session_ref=?2", .{ @as(u64, 2000 + shown.len - at), &refs[index] });
            var used = std.atomic.Value(u64).init(0);
            const bytes = try testingSessionList(storage, tmp, .{ .before = 2001 + shown.len }, &used, 9);
            defer std.testing.allocator.free(bytes);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer parsed.deinit();
            const rows = parsed.value.object.get("sessions").?.array.items;
            try std.testing.expectEqual(shown.len, rows.len);
            for (rows, shown) |row, index| {
                var label: [16]u8 = undefined;
                try std.testing.expectEqualStrings(&refs[index], row.object.get("reference").?.string);
                try std.testing.expectEqualStrings(try std.fmt.bufPrint(&label, "sl9-{d}", .{index}), row.object.get("label").?.string);
                try std.testing.expectEqualStrings(kinds[index % kinds.len], row.object.get("work").?.object.get("state").?.object.get("kind").?.string);
            }
        }
    }.run);
}

test "creating a Session takes the same work however many Sessions exist, in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const few = TwinRounds.start(&storage);
            _ = try configureTestSession(&storage, "creation-rounds-few");
            const few_rounds = few.taken();
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO session(session_ref,provider," ++
                "revision,created_at,created_seq,birth_id) " ++
                "WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<2000) " ++
                "SELECT 100000+value,'codex',1,1,value+1000000,value+1000000 FROM sequence", .{});
            const many = TwinRounds.start(&storage);
            _ = try configureTestSession(&storage, "creation-rounds-many");
            try std.testing.expectEqual(few_rounds, many.taken());
        }
    }.run);
}

test "scoped refresh batches distinct Sessions regardless of repeated changes or membership" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var root: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = root[0..try tmp.dir.realPath(std.testing.io, &root)];
            var other_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const other = try canonicalCwd(std.testing.io, &other_buffer);
            const creator = try configureTestSession(&storage, "scoped-creator");
            const late = try configureTestSession(&storage, "scoped-late");
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ creator.slice(), late.slice() });
            var request: protocol.ListSessions = .{ .workspace = .{}, .since = .{ .instance = storage.instance, .generation = storage.commitGeneration() } };
            var command = try completeConfiguration("scoped-repeat", "", workspace, "model");
            const repeated = (try storage.configure(&command, .{})).accepted.session.slice()[0..change_ring.id_bytes].*;
            for ([_]usize{ 0, change_ring.capacity - 1 }) |extra| {
                repeat(&storage, repeated, extra);
                try request.workspace.?.set(workspace);
                try check(&storage, &tmp, request, &.{repeated});
                try request.workspace.?.set(other);
                try check(&storage, &tmp, request, &.{});
            }
            request.since.?.generation = storage.commitGeneration();
            var archive: protocol.SessionArchiveCommand = .{ .archived = true };
            try archive.key.set("scoped-late-archive");
            try archive.session.set(late.slice());
            try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
            repeat(&storage, repeated, change_ring.capacity - 1);
            var expected = [_]change_ring.Id{ creator.slice()[0..change_ring.id_bytes].*, late.slice()[0..change_ring.id_bytes].* };
            std.mem.sort(change_ring.Id, &expected, {}, testingIdLess);
            try check(&storage, &tmp, request, &expected);
        }

        fn repeat(storage: *Store, id: change_ring.Id, count: usize) void {
            var touched: change_ring.Touched = .{};
            touched.touch(&id);
            const changes = storage.lockChanges();
            defer storage.unlockChanges();
            for (0..count) |_| changes.record(storage.commitGeneration(), &touched, null);
        }

        fn check(storage: *Store, tmp: *std.testing.TmpDir, request: protocol.ListSessions, expected: []const change_ring.Id) !void {
            const page = try TestingListing.read(storage, tmp, request);
            try std.testing.expectEqual(protocol.ListDelta.changed, page.delta);
            try page.expectReferences(expected);
            try std.testing.expect(page.next == null);
            const entry = try store_core.enterFixture(storage.testingLane(), .none);
            defer entry.release();
            const Counter = struct {
                reader: reads_domain.ReadAccess,
                reads: usize = 0,

                pub fn readEach(self: *@This(), comptime S: type, args: S.Args, limit: u64, visitor: anytype) void {
                    self.reads += 1;
                    self.reader.readEach(S, args, limit, visitor);
                }
            };
            var counter: Counter = .{ .reader = .open(&entry) };
            defer counter.reader.deinit();
            var scratch: session_list_read_domain.Scratch = .{};
            var read: session_list_read_domain.Reading = .{ .request = &request, .scratch = &scratch };
            defer read.deinit();
            var ran: ?session_list_read_domain.Reading.Stage = null;
            var statements: usize = 0;
            while (try read.step(&counter, storage, ran)) |stage| {
                if (stage == .candidates) statements += counter.reads;
                counter.reads = 0;
                try counter.reader.run();
                ran = stage;
            }
            try std.testing.expectEqual(1, statements);
        }
    }.run);
}

test "a scoped changed page returns only its own Sessions in bounded rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var root: [protocol.max_store_bytes]u8 = undefined;
            const workspace = root[0..try tmp.dir.realPath(std.testing.io, &root)];
            var nested = try tmp.dir.createDirPathOpen(std.testing.io, "other", .{});
            defer nested.close(std.testing.io);
            var other_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const other = other_buffer[0..try nested.realPath(std.testing.io, &other_buffer)];
            const watched = try configure(&storage, "scoped-watched", "", workspace);
            var request: protocol.ListSessions = .{ .workspace = .{}, .since = .{ .instance = storage.instance, .generation = storage.commit_generation.load(.acquire) } };
            try request.workspace.?.set(workspace);
            _ = try configure(&storage, "scoped-watched-again", &watched, workspace);
            const alone = try rounds(&storage, &tmp, request, &watched);
            for (1..change_ring.capacity) |index| {
                var key: [32]u8 = undefined;
                _ = try configure(&storage, try std.fmt.bufPrint(&key, "scoped-other-{d}", .{index}), "", other);
            }
            {
                const changes = storage.lockChanges();
                defer storage.unlockChanges();
                try std.testing.expect(changes.walk(request.since.?.generation) != .forgotten);
            }
            const per_round = session_list.session_list_page_size * @import("../pass_plan.zig").capacity(.read);
            const extra = (change_ring.capacity - 1) / per_round;
            try std.testing.expectEqual(alone + extra, try rounds(&storage, &tmp, request, &watched));
        }

        fn configure(store: *Store, key: []const u8, session: []const u8, place: []const u8) !change_ring.Id {
            var command = try completeConfiguration(key, session, place, "model");
            const configured = try store.configure(&command, .{});
            try std.testing.expect(configured == .accepted);
            return configured.accepted.session.slice()[0..protocol.session_id_bytes].*;
        }

        fn rounds(store: *Store, dir: *std.testing.TmpDir, request: protocol.ListSessions, watched: *const change_ring.Id) !u16 {
            const counter = TwinRounds.start(store);
            const page = try TestingListing.read(store, dir, request);
            const taken = counter.taken();
            try std.testing.expectEqual(protocol.ListDelta.changed, page.delta);
            try page.expectReferences(&.{watched.*});
            try std.testing.expect(page.next == null);
            return taken;
        }
    }.run);
}

test "Session list delta caps seeds and ancestors and restarts in creation order" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const since: protocol.SinceToken = .{ .instance = storage.instance, .generation = storage.commitGeneration() };
            const fixed = try configureTestSession(&storage, "delta-fixed");
            var ids: [513]change_ring.Id = undefined;
            ids[0] = fixed.slice()[0..change_ring.id_bytes].*;
            var count: usize = 1;
            const limit = session_list_read_domain.delta_limit;
            try store_testing.statisticsSay(&storage, "action_operation", .crowded);
            defer store_testing.restoreStatistics(&storage, "action_operation");
            for ([_]usize{ 1, 32, limit - 1, limit, 512 }) |others| {
                while (count <= others) : (count += 1) {
                    var key: [32]u8 = undefined;
                    const peer = try configureTestSession(&storage, try std.fmt.bufPrint(&key, "delta-peer-{d}", .{count}));
                    ids[count] = peer.slice()[0..change_ring.id_bytes].*;
                }
                if (count == ids.len) {
                    const installed = @import("../../tool_record.zig").built_in_tool_set;
                    const opening = @import("../opening.zig");
                    for (installed.records, 0..) |_, n| try opening.saveHostToolSet(&storage, &.{
                        .records = installed.records[0..n],
                        .digests = installed.digests[0..n],
                    });
                    try opening.saveHostToolSet(&storage, &installed);
                }
                var expected = ids;
                if (count <= limit) std.mem.sort(change_ring.Id, expected[0..count], {}, testingIdLess) else std.mem.reverse(change_ring.Id, expected[0..count]);
                inline for (.{ "tool_record", "session", "session_revision", "tool_set_member" }) |table| {
                    try store_testing.statisticsSay(&storage, table, .empty);
                    defer store_testing.restoreStatistics(&storage, table);
                    var next: ?protocol.ListSessions = .{ .since = since };
                    var seen: usize = 0;
                    var counter: store_testing.ReadWork = .{};
                    try counter.begin(case, &storage);
                    defer counter.cancel();
                    while (next) |request| {
                        const page = try TestingListing.read(&storage, &tmp, request);
                        try std.testing.expectEqual(if (count <= limit) protocol.ListDelta.changed else protocol.ListDelta.full, page.delta);
                        const end = @min(count, seen + protocol.session_list_page_size);
                        try page.expectReferences(expected[seen..end]);
                        seen = end;
                        next = page.next;
                    }
                    const cost = try counter.finish();
                    try std.testing.expectEqual(count, seen);
                    const pages = try std.math.divCeil(usize, count, protocol.session_list_page_size);
                    const per_page: u64 = switch (case.engine) {
                        .mysql => if (count <= limit) 900 else 450,
                        .sqlite => if (count <= limit) 13000 else 8000,
                    };
                    std.debug.print("delta {s} {s} {d} pages {d} work {d}\n", .{ @tagName(case.engine), table, count, pages, cost });
                    try std.testing.expect(cost > 0 and cost <= pages * per_page);
                }
            }
            const recent: protocol.SinceToken = .{ .instance = storage.instance, .generation = storage.commitGeneration() };
            const leaf = try configureTestSession(&storage, "delta-leaf");
            const last = try store_testing.queryU64(&storage, "SELECT created_seq FROM session WHERE session_ref=?1", .{leaf.slice()});
            const parents = std.mem.sliceAsBytes(ids[ids.len - limit ..]);
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=substr(?1,1+6*(created_seq-?2),6) WHERE created_seq>=?2", .{ parents, last - limit + 1 });
            const overflow = try TestingListing.read(&storage, &tmp, .{ .since = recent });
            try std.testing.expectEqual(protocol.ListDelta.full, overflow.delta);
            var newest: [protocol.session_list_page_size]change_ring.Id = undefined;
            newest[0] = leaf.slice()[0..change_ring.id_bytes].*;
            for (newest[1..], 1..) |*ref, age| ref.* = ids[count - age];
            try overflow.expectReferences(&newest);
            const fresh = try TestingListing.read(&storage, &tmp, .{ .since = overflow.since });
            try std.testing.expectEqual(protocol.ListDelta.changed, fresh.delta);
            try fresh.expectReferences(&.{});
        }
    }.run);
}

test "Session list changed page adds one round for each 64 changed Sessions past the first 64" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            for ([_]usize{ 1, 9, 64, 65, 130 }, 0..) |count, round| {
                const since: protocol.SinceToken = .{ .instance = storage.instance, .generation = storage.commit_generation.load(.acquire) };
                for (0..count) |index| {
                    var key: [32]u8 = undefined;
                    _ = try configure(&storage, try std.fmt.bufPrint(&key, "changed-budget-{d}-{d}", .{ round, index }), "", workspace);
                }
                var meter: RoundMeter = .{ .storage = &storage };
                meter.start();
                const page = try TestingListing.read(&storage, &tmp, .{ .since = since });
                try meter.stop(.readChangedSessionList);
                try std.testing.expectEqual(protocol.ListDelta.changed, page.delta);
                try std.testing.expectEqual(count > protocol.session_list_page_size, page.next != null);
                const measured = meter.measured.get(.readChangedSessionList).?;
                try std.testing.expectEqual(round_budgets.get(.readChangedSessionList) + (count - 1) / 64, measured.rounds);
                if (case.engine == .mysql) try std.testing.expectEqual(measured.shape.expected(), measured.shape.queries);
            }
        }

        fn configure(store: *Store, key: []const u8, session: []const u8, place: []const u8) !change_ring.Id {
            var command = try completeConfiguration(key, session, place, "model");
            const configured = try store.configure(&command, .{});
            try std.testing.expect(configured == .accepted);
            return configured.accepted.session.slice()[0..change_ring.id_bytes].*;
        }
    }.run);
}

test "SH-110 a changed page of eight changed Sessions takes its pass budget on every engine" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try pageBudget(case, false);
            try pageBudget(case, true);
        }

        fn pageBudget(case: *store_testing.Case, converted: bool) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            if (converted) try @import("../old_store.zig").openBeforeMail(case, &storage, &tmp) else try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const since: protocol.SinceToken = .{ .instance = storage.instance, .generation = storage.commit_generation.load(.acquire) };
            for (0..protocol.session_list_page_size) |index| {
                var key: [32]u8 = undefined;
                var command = try completeConfiguration(try std.fmt.bufPrint(&key, "changed-passes-{d}", .{index}), "", workspace, "model");
                try std.testing.expect(try storage.configure(&command, .{}) == .accepted);
            }
            var meter: RoundMeter = .{ .storage = &storage };
            meter.start();
            const page = try TestingListing.read(&storage, &tmp, .{ .since = since });
            try meter.stop(.readChangedSessionList);
            try std.testing.expectEqual(protocol.ListDelta.changed, page.delta);
            try std.testing.expect(page.next == null);
            try std.testing.expectEqual(protocol.session_list_page_size, page.count);
            const measured = meter.measured.get(.readChangedSessionList).?;
            try std.testing.expectEqual(round_budgets.get(.readChangedSessionList), measured.rounds);
            try std.testing.expectEqual(@as(u64, pass_budgets.get(.readChangedSessionList).?), measured.shape.access_passes);
            if (case.engine == .mysql) try std.testing.expectEqual(measured.shape.expected(), measured.shape.queries);
        }
    }.run);
}

test "Session list changed page round budget holds for a changed root with sixteen descendants" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const root = try configure(&storage, "changed-subtree-root", "", workspace);
            var name: [48]u8 = undefined;
            for (0..16) |index| {
                const child = try configure(&storage, try std.fmt.bufPrint(&name, "changed-subtree-{d}", .{index}), "", workspace);
                try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ &root, &child });
            }
            const since: protocol.SinceToken = .{ .instance = storage.instance, .generation = storage.commit_generation.load(.acquire) };
            _ = try configure(&storage, "changed-subtree-root-again", &root, workspace);
            var used = std.atomic.Value(u64).init(0);
            var meter: RoundMeter = .{ .storage = &storage };
            meter.start();
            const bytes = try testingSessionList(&storage, &tmp, .{ .since = since }, &used, 1);
            defer std.testing.allocator.free(bytes);
            try meter.stop(.readChangedSessionList);
            try std.testing.expectEqual(round_budgets.get(.readChangedSessionList), meter.measured.get(.readChangedSessionList).?.rounds);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings("changed", parsed.value.object.get("delta").?.string);
            const rows = parsed.value.object.get("sessions").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), rows.len);
            try std.testing.expectEqualStrings(&root, rows[0].object.get("reference").?.string);
            try std.testing.expectEqualStrings("16", rows[0].object.get("descendant_count").?.string);
        }

        fn configure(store: *Store, key: []const u8, session: []const u8, place: []const u8) !change_ring.Id {
            var command = try completeConfiguration(key, session, place, "model");
            const configured = try store.configure(&command, .{});
            try std.testing.expect(configured == .accepted);
            return configured.accepted.session.slice()[0..change_ring.id_bytes].*;
        }
    }.run);
}

test "Session list shows every chat of a creator cycle" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const healthy = try configureTestSession(&storage, "page-cycle-healthy");
            const child = try configureTestSession(&storage, "page-cycle-child");
            const left = try configureTestSession(&storage, "page-cycle-left");
            const right = try configureTestSession(&storage, "page-cycle-right");
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ healthy.slice(), child.slice() });
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ right.slice(), left.slice() });
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ left.slice(), right.slice() });
            const listing = try TestingListing.read(&storage, &tmp, .{});
            try std.testing.expectEqual(@as(usize, 4), listing.count);
        }
    }.run);
}

test "Session list refresh answers in full when a changed chat is in a creator cycle" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const since: protocol.SinceToken = .{ .instance = storage.instance, .generation = storage.commit_generation.load(.acquire) };
            const root = try configure(&storage, "cycle-root", workspace);
            const child = try configure(&storage, "cycle-child", workspace);
            const left = try configure(&storage, "cycle-left", workspace);
            const right = try configure(&storage, "cycle-right", workspace);
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ &root, &child });
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ &right, &left });
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ &left, &right });
            const listing = try TestingListing.read(&storage, &tmp, .{ .since = since });
            try std.testing.expectEqual(protocol.ListDelta.full, listing.delta);
            try std.testing.expectEqual(@as(usize, 4), listing.count);
        }

        fn configure(store: *Store, key: []const u8, place: []const u8) !change_ring.Id {
            var command = try completeConfiguration(key, "", place, "model");
            const configured = try store.configure(&command, .{});
            try std.testing.expect(configured == .accepted);
            return configured.accepted.session.slice()[0..change_ring.id_bytes].*;
        }
    }.run);
}

test "a list row reads the same steps however long its Session's history, in rounds" {
    try store_testing.forEachEngine(struct {
        const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "row-rounds");
            try stopped(&storage, &tmp, session.slice(), "row-rounds-0");
            try answerTestTurn(&storage, &tmp, session.slice(), "row-rounds-short", &answer);
            const short = try rowRounds(&storage, &tmp, session.slice());
            inline for (1..33) |turn| try stopped(&storage, &tmp, session.slice(), std.fmt.comptimePrint("row-rounds-{d}", .{turn}));
            try answerTestTurn(&storage, &tmp, session.slice(), "row-rounds-long", &answer);
            try std.testing.expect(short > 0);
            try std.testing.expectEqual(short, try rowRounds(&storage, &tmp, session.slice()));
        }

        fn stopped(store: *Store, dir: *std.testing.TmpDir, session: []const u8, comptime name: []const u8) !void {
            try answerTestTurn(store, dir, session, name ++ "-answer", &answer);
            try submitTestMessage(store, dir, name ++ "-queued-file", name ++ "-queued", session, "excluded");
            var stop = try completeSessionStop(name ++ "-stop", session);
            try std.testing.expect(store.stopSession(&stop, .{}) == .accepted);
        }

        fn rowRounds(store: *Store, dir: *std.testing.TmpDir, session: []const u8) !u16 {
            var used = std.atomic.Value(u64).init(0);
            const counter = TwinRounds.start(store);
            std.testing.allocator.free(try testingSessionList(store, dir, .{}, &used, 79));
            const taken = counter.taken();
            var listed = try testingListRow(store, dir, session);
            defer listed.deinit();
            try std.testing.expectEqualStrings("finished", listed.get(&.{ "work", "state", "kind" }).string);
            return taken;
        }
    }.run);
}

test "SL-3: Session list dates meaningful work transitions" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try execution(case);
            try permissions(case, false);
            try permissions(case, true);
            try owed(case, false);
            try owed(case, true);
            inline for (.{ .continuation, .failure, .stop }) |outcome| try compaction(case, outcome);
            try missingProjection(case);
        }

        fn expectClock(store: *Store, tmp: *std.testing.TmpDir, session: []const u8, expected: u64) !void {
            var row = try testingListRow(store, tmp, session);
            defer row.deinit();
            try std.testing.expectEqual(expected, try row.number(&.{"state_change_at"}));
        }

        fn execution(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var store: Store = undefined;
            try store_testing.testingStore(case, &store, &tmp, std.testing.io);
            defer store.close() catch unreachable;
            const session = try configureTestSession(&store, "sl3-execution-config");
            try store_testing.exec(&store, "UPDATE session SET created_at=100 WHERE session_ref=?1", .{session.slice()});
            try expectClock(&store, &tmp, session.slice(), 100);
            try submitTestMessage(&store, &tmp, "sl3-first", "sl3-first-key", session.slice(), "first");
            try store_testing.exec(&store, "UPDATE admission SET admitted_at=120 WHERE command_key='sl3-first-key'", .{});
            try expectClock(&store, &tmp, session.slice(), 120);
            const first = (try store.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.exec(&store, "UPDATE conversation_entry SET recorded_at=150 WHERE session_ref=?1 AND entry_kind=1", .{session.slice()});
            try expectClock(&store, &tmp, session.slice(), 150);
            try store.settleModelAttemptFailure(first, .{ .uncorrelated = "temporary" }, .{ .retryable = .{ .waits_ms = .{ 1, 1, 1 } } }, .{});
            try expectClock(&store, &tmp, session.slice(), 150);
            try store_testing.exec(&store, "UPDATE model_call SET retry_due_at_ms=1 WHERE operation_id=?1", .{first.operation_id});
            const retry = (try shared_fixtures.admitRetryForTesting(&store)).?.permit.binding;
            try expectClock(&store, &tmp, session.slice(), 150);
            try store_testing.settleItemsForTesting(&store, &tmp, retry, &.{"{\"type\":\"message\",\"id\":\"done\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}"}, "done");
            try store_testing.exec(&store, "UPDATE turn SET outcome_at=200 WHERE session_ref=?1", .{session.slice()});
            try expectClock(&store, &tmp, session.slice(), 200);
            try submitTestMessage(&store, &tmp, "sl3-queued", "sl3-queued-key", session.slice(), "next");
            try store_testing.exec(&store, "UPDATE admission SET admitted_at=300 WHERE command_key='sl3-queued-key'", .{});
            try expectClock(&store, &tmp, session.slice(), 300);
            var stop = try completeSessionStop("sl3-stop", session.slice());
            try std.testing.expect(store.stopSession(&stop, .{}) == .accepted);
            try store_testing.exec(&store, "UPDATE command SET stopped_at=350 WHERE command_key='sl3-stop'", .{});
            try expectClock(&store, &tmp, session.slice(), 350);
        }

        fn permissions(case: *store_testing.Case, deny_last: bool) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var store: Store = undefined;
            try store_testing.testingStore(case, &store, &tmp, std.testing.io);
            defer store.close() catch unreachable;
            const session = try configureTestSessionAsk(&store, "sl3-permission-config");
            try submitTestMessage(&store, &tmp, "sl3-permission-input", "sl3-permission-key", session.slice(), "propose");
            const model = (try store.admitNextModelAttempt(.{})).?.permit.binding;
            try shared_fixtures.settleTwoActionsForTesting(&store, &tmp, model, "sl3-permission-tools");
            try store_testing.exec(&store, "UPDATE session SET created_at=100 WHERE session_ref=?1", .{session.slice()});
            try store_testing.exec(&store, "UPDATE conversation_entry SET recorded_at=150 WHERE session_ref=?1 AND entry_kind=1", .{session.slice()});
            try store_testing.exec(&store, "UPDATE model_call SET resolved_at=200 WHERE session_ref=?1 AND resolved_at IS NOT NULL", .{session.slice()});
            try expectClock(&store, &tmp, session.slice(), 200);
            const first = try store_testing.queryU64(&store, "SELECT min(action_id) FROM action_operation WHERE session_ref=?1", .{session.slice()});
            const second = try store_testing.queryU64(&store, "SELECT max(action_id) FROM action_operation WHERE session_ref=?1", .{session.slice()});
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = first, .decision = .allow_once };
            try allow.key.set("sl3-first-allow");
            try allow.session.set(session.slice());
            try std.testing.expect(store.decidePermission(&allow, .{}) == .accepted);
            try store_testing.exec(&store, "UPDATE action_operation SET decided_at=300 WHERE action_id=?1", .{first});
            try expectClock(&store, &tmp, session.slice(), 200);
            const action = (try store.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
            try store.acknowledgeAction(action, .{});
            allow.action_id = second;
            allow.decision = if (deny_last) .deny else .allow_once;
            try allow.key.set("sl3-second-decision");
            try std.testing.expect(store.decidePermission(&allow, .{}) == .accepted);
            if (deny_last) {
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&store, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND decided_at IS NULL AND resolution_code='denied'", .{second}));
                try store_testing.exec(&store, "UPDATE action_operation SET resolved_at=400 WHERE action_id=?1", .{second});
            } else {
                try store_testing.exec(&store, "UPDATE action_operation SET decided_at=400 WHERE action_id=?1", .{second});
            }
            try expectClock(&store, &tmp, session.slice(), 400);
            _ = try store.settleActionAttempt(action, .succeeded, "done", .{});
            try store_testing.exec(&store, "UPDATE action_operation SET resolved_at=500 WHERE action_id=?1", .{first});
            try expectClock(&store, &tmp, session.slice(), 400);
        }

        fn owed(case: *store_testing.Case, finished: bool) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var store: Store = undefined;
            try store_testing.testingStore(case, &store, &tmp, std.testing.io);
            defer store.close() catch unreachable;
            const root = try configureTestSession(&store, "sl3-owed-root");
            if (finished) {
                const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
                try answerTestTurn(&store, &tmp, root.slice(), "sl3-owed-answer", &answer);
                try store_testing.exec(&store, "UPDATE conversation_entry SET recorded_at=150 WHERE session_ref=?1 AND entry_kind=1", .{root.slice()});
                try store_testing.exec(&store, "UPDATE turn SET outcome_at=200 WHERE session_ref=?1", .{root.slice()});
            }
            try store_testing.exec(&store, "UPDATE session SET created_at=100 WHERE session_ref=?1", .{root.slice()});
            const child = try configureTestSession(&store, "sl3-owed-child");
            try store_testing.attach(&store, root.slice(), child.slice());
            try submitTestMessage(&store, &tmp, "sl3-owed-input", "sl3-owed-key", child.slice(), "work");
            try store_testing.exec(&store, "UPDATE admission SET admitted_at=300 WHERE command_key='sl3-owed-key'", .{});
            try shared_fixtures.refreshFrontierForTesting(&store, child.slice());
            try store_testing.drainPeerMail(&store);
            try expectClock(&store, &tmp, root.slice(), 300);
        }

        const CompactionOutcome = enum { continuation, failure, stop };

        fn compaction(case: *store_testing.Case, outcome: CompactionOutcome) !void {
            errdefer std.debug.print("SL-3 compaction {s} failed\n", .{@tagName(outcome)});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var store: Store = undefined;
            try store_testing.testingStore(case, &store, &tmp, std.testing.io);
            defer store.close() catch unreachable;
            const session = try configureTestSession(&store, "sl3-compaction-config");
            var patch: @import("../../wire_request.zig").ConfigureCommand = .{};
            try patch.key.set("sl3-compaction-settings");
            try patch.session.set(session.slice());
            patch.configuration.compaction_trigger.state = .value;
            try patch.configuration.compaction_trigger.value.set("1");
            patch.configuration.output_reservation.state = .value;
            try patch.configuration.output_reservation.value.set("1");
            try std.testing.expect(try store.configure(&patch, .{}) == .accepted);
            try submitTestMessage(&store, &tmp, "sl3-compact-first", "sl3-compact-first-key", session.slice(), "original");
            const first = (try store.admitNextModelAttempt(.{})).?.permit.binding;
            try store.settleModelAttemptFailure(first, .{ .uncorrelated = "provider_failure" }, .ordinary, .{});
            try submitTestMessage(&store, &tmp, "sl3-compact-next", "sl3-compact-next-key", session.slice(), "pending");
            try store_testing.exec(&store, "UPDATE session SET created_at=100 WHERE session_ref=?1", .{session.slice()});
            try store_testing.exec(&store, "UPDATE conversation_entry SET recorded_at=150 WHERE session_ref=?1 AND entry_kind=1", .{session.slice()});
            try store_testing.exec(&store, "UPDATE turn SET outcome_at=200 WHERE session_ref=?1 AND outcome_at IS NOT NULL", .{session.slice()});
            try store_testing.exec(&store, "UPDATE admission SET admitted_at=300 WHERE command_key='sl3-compact-next-key'", .{});
            const compact = (try store.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(@import("../domain/historical.zig").ModelOperationKind.compaction, try store.modelOperationKind(compact));
            try expectClock(&store, &tmp, session.slice(), 300);
            switch (outcome) {
                .continuation => {
                    try store.settleModelAttemptFailure(compact, .{ .uncorrelated = "temporary" }, .{ .retryable = .{ .waits_ms = .{ 1, 1, 1 } } }, .{});
                    try expectClock(&store, &tmp, session.slice(), 300);
                    try store_testing.exec(&store, "UPDATE model_call SET retry_due_at_ms=1 WHERE operation_id=?1", .{compact.operation_id});
                    const retry = (try shared_fixtures.admitRetryForTesting(&store)).?.permit.binding;
                    try expectClock(&store, &tmp, session.slice(), 300);
                    try store_testing.settleCompactionForTesting(&store, &tmp, retry, &.{.compaction});
                    _ = (try store.admitNextModelAttempt(.{})).?.permit.binding;
                    try store_testing.exec(&store, "UPDATE conversation_entry SET recorded_at=400 WHERE source_admission_id=(SELECT admission_id FROM admission WHERE command_key='sl3-compact-next-key')", .{});
                },
                .failure => {
                    try store.settleModelAttemptFailure(compact, .{ .uncorrelated = "bad_compaction" }, .ordinary, .{});
                    try store_testing.exec(&store, "UPDATE turn SET outcome_at=400 WHERE turn_id=?1", .{compact.turn_id});
                },
                .stop => {
                    var stop = try completeSessionStop("sl3-compact-stop", session.slice());
                    try std.testing.expect(store.stopSession(&stop, .{}) == .accepted);
                    try store_testing.exec(&store, "UPDATE command SET stopped_at=400 WHERE command_key='sl3-compact-stop'", .{});
                    try store_testing.exec(&store, "UPDATE turn SET outcome_at=400 WHERE turn_id=?1 AND outcome_at IS NOT NULL", .{compact.turn_id});
                },
            }
            try expectClock(&store, &tmp, session.slice(), 400);
        }

        fn missingProjection(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var store: Store = undefined;
            try store_testing.testingStore(case, &store, &tmp, std.testing.io);
            defer store.close() catch unreachable;
            const session = try configureTestSession(&store, "sl3-missing-config");
            const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
            try answerTestTurn(&store, &tmp, session.slice(), "sl3-missing-first", &answer);
            try answerTestTurn(&store, &tmp, session.slice(), "sl3-missing-latest", &answer);
            try store_testing.exec(&store, "DELETE FROM conversation_entry WHERE source_admission_id=(SELECT first_admission_id FROM turn WHERE session_ref=?1 ORDER BY turn_id DESC LIMIT 1)", .{session.slice()});
            const listing = try TestingListing.read(&store, &tmp, .{});
            try std.testing.expectEqual(@as(usize, 0), listing.count);
        }
    }.run);
}

test "SL-4: changed Session pages include eligible creator ancestors" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const Change = struct {
                fn configure(store: *Store, workspace_path: []const u8, session: []const u8, ordinal: usize) !change_ring.Id {
                    var buffer: [64]u8 = undefined;
                    const key = try std.fmt.bufPrint(&buffer, "sl4-config-{d}", .{ordinal});
                    var command = try completeConfiguration(key, session, workspace_path, "model-a");
                    command.configuration.label.state = .value;
                    try command.configuration.label.value.set(try std.fmt.bufPrint(&buffer, "label-{d}", .{ordinal}));
                    const result = try store.configure(&command, .{});
                    try std.testing.expect(result == .accepted);
                    return result.accepted.session.slice()[0..change_ring.id_bytes].*;
                }

                fn expectArchive(store: *Store, dir: *std.testing.TmpDir, list: protocol.ListSessions, id: *const change_ring.Id, state: []const u8) !void {
                    var used = std.atomic.Value(u64).init(0);
                    const bytes = try testingSessionList(store, dir, list, &used, 104);
                    defer std.testing.allocator.free(bytes);
                    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                    defer parsed.deinit();
                    for (parsed.value.object.get("sessions").?.array.items) |row| {
                        if (!std.mem.eql(u8, row.object.get("reference").?.string, id)) continue;
                        try std.testing.expectEqualStrings(state, row.object.get("archive_state").?.string);
                        return;
                    }
                    return error.TestUnexpectedResult;
                }
            };
            var ids: [14]change_ring.Id = undefined;
            for (&ids, 0..) |*id, index| id.* = try Change.configure(&storage, workspace, "", index);
            std.mem.sort(change_ring.Id, &ids, {}, testingIdLess);
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ &ids[0], &ids[1] });
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ &ids[1], &ids[13] });
            const before = try TestingListing.read(&storage, &tmp, .{});
            for (ids[2..12], 0..) |id, index| _ = try Change.configure(&storage, workspace, &id, 20 + index);
            _ = try Change.configure(&storage, workspace, &ids[13], 40);
            var request: protocol.ListSessions = .{ .since = before.since };
            const first = try TestingListing.read(&storage, &tmp, request);
            try std.testing.expectEqual(protocol.ListDelta.changed, first.delta);
            try first.expectReferences(ids[0..8]);
            try std.testing.expect(first.next != null);
            const archived = try TestingListing.read(&storage, &tmp, .{ .since = before.since, .archive = .archived });
            try archived.expectReferences(ids[2..10]);
            const second = try TestingListing.read(&storage, &tmp, first.next.?);
            const expected_tail = [_]change_ring.Id{ ids[8], ids[9], ids[10], ids[11], ids[13] };
            try second.expectReferences(&expected_tail);
            try std.testing.expect(second.next == null);
            try std.testing.expectEqual(first.since.generation, second.since.generation);

            var archive: protocol.SessionArchiveCommand = .{ .archived = true };
            try archive.key.set("sl4-archive");
            try archive.session.set(&ids[1]);
            try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
            var replay = first.next.?;
            replay.changed.?.after_reference = ids[0];
            const updated = try TestingListing.read(&storage, &tmp, replay);
            try updated.expectReferences(ids[2..10]);
            try std.testing.expectEqual(first.since.generation, updated.since.generation);
            request.since = second.since;
            const removed = try TestingListing.read(&storage, &tmp, request);
            try removed.expectReferences(&.{ ids[0], ids[1] });
            try Change.expectArchive(&storage, &tmp, request, &ids[1], "archived");
            _ = try Change.configure(&storage, workspace, &ids[13], 41);
            request.since = removed.since;
            const cut = try TestingListing.read(&storage, &tmp, request);
            try cut.expectReferences(&.{ids[13]});
            archive.archived = false;
            try archive.key.set("sl4-restore");
            try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
            request.since = cut.since;
            const restored = try TestingListing.read(&storage, &tmp, request);
            try restored.expectReferences(&.{ ids[0], ids[1] });
            try Change.expectArchive(&storage, &tmp, request, &ids[1], "active");
        }
    }.run);
}

test "SL-1: Session list rolls up eligible descendants beyond the page" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var config = try completeConfiguration("rollup-root", "", workspace, "model-a");
            config.configuration.tools = try .of(&.{ "bash", "start_agent" });
            const root = (try storage.configure(&config, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "rollup-message", "rollup-key", root.slice(), "start children");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var calls: [10]TestingCall = undefined;
            for (&calls, 0..) |*call, index| {
                const id = try std.fmt.allocPrint(arena.allocator(), "rollup-child-{d}", .{index});
                call.* = .{ .item_id = id, .name = "start_agent", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "{}", .decoded_arguments = "{}" };
            }
            try settleCallsForTesting(&storage, &tmp, model, "rollup-calls", &calls);
            const Capture = struct {
                child: protocol.Bounded(protocol.session_id_bytes) = .{},
                fn call(context: *anyopaque, admission: Store.MessageAdmission) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.child.set(admission.session) catch unreachable;
                }
            };
            var first: Capture = .{};
            for (0..calls.len) |index| {
                const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                var spec = try shared_fixtures.testingAgentSpec(&.{ "bash", "start_agent" }, "ask");
                var capture: Capture = .{};
                try std.testing.expect(try storage.startAgent(action.binding, root.slice(), "child task", index == 0, &spec, .{ .context = &capture, .call = Capture.call }, .{}) == .started);
                if (index == 0) first = capture;
            }
            const child_model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE turn_id=?1 AND session_ref=?2", .{ child_model.turn_id, first.child.slice() }));
            try settleCallsForTesting(&storage, &tmp, child_model, "rollup-nested-call", &.{.{
                .item_id = "rollup-nested",
                .name = "start_agent",
                .encoded_call_id = "rollup-nested",
                .decoded_call_id = "rollup-nested",
                .encoded_arguments = "{}",
                .decoded_arguments = "{}",
            }});
            const nested_action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            var nested_spec = try shared_fixtures.testingAgentSpec(&.{"bash"}, "ask");
            var nested: Capture = .{};
            try std.testing.expect(try storage.startAgent(nested_action.binding, first.child.slice(), "nested task", false, &nested_spec, .{ .context = &nested, .call = Capture.call }, .{}) == .started);
            var reached_nested = false;
            var before_question: protocol.SinceToken = undefined;
            for (0..20) |_| {
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const is_nested = try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE turn_id=?1 AND session_ref=?2", .{ next.turn_id, nested.child.slice() });
                if (is_nested == 1) {
                    before_question = (try TestingListing.read(&storage, &tmp, .{})).since;
                    try settleCallsForTesting(&storage, &tmp, next, "rollup-question", &.{.{
                        .item_id = "rollup-bash",
                        .name = "bash",
                        .encoded_call_id = "rollup-bash",
                        .decoded_call_id = "rollup-bash",
                        .encoded_arguments = "{\\\"description\\\":\\\"Review\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
                        .decoded_arguments = "{\"description\":\"Review\",\"cmd\":\"true\",\"timeout_ms\":null}",
                    }});
                    reached_nested = true;
                    break;
                }
                try store_testing.settleItemsForTesting(&storage, &tmp, next, &.{"{\"type\":\"message\",\"id\":\"done\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}"}, "done");
            }
            try std.testing.expect(reached_nested);
            var affected = [_]change_ring.Id{
                root.slice()[0..change_ring.id_bytes].*,
                first.child.slice()[0..change_ring.id_bytes].*,
                nested.child.slice()[0..change_ring.id_bytes].*,
            };
            std.mem.sort(change_ring.Id, &affected, {}, testingIdLess);
            const delta = try TestingListing.read(&storage, &tmp, .{ .since = before_question });
            try std.testing.expectEqual(protocol.ListDelta.changed, delta.delta);
            try delta.expectReferences(&affected);
            try store_testing.exec(&storage, "UPDATE session SET created_at=100 WHERE created_at>0", .{});
            try store_testing.exec(&storage, "UPDATE admission SET admitted_at=110 WHERE admitted_at>0", .{});
            try store_testing.exec(&storage, "UPDATE conversation_entry SET recorded_at=CASE WHEN session_ref=?1 THEN 300 WHEN session_ref=?2 THEN 200 ELSE 150 END WHERE recorded_at>0", .{ nested.child.slice(), first.child.slice() });
            try store_testing.exec(&storage, "UPDATE turn SET outcome_at=CASE WHEN session_ref=?1 THEN 150 WHEN session_ref=?2 THEN 200 ELSE 180 END WHERE outcome_at IS NOT NULL", .{ root.slice(), first.child.slice() });
            try store_testing.exec(&storage, "UPDATE model_call SET resolved_at=CASE WHEN session_ref=?1 THEN 400 ELSE 150 END WHERE resolved_at IS NOT NULL", .{nested.child.slice()});
            var root_row = try testingListRow(&storage, &tmp, root.slice());
            defer root_row.deinit();
            try std.testing.expectEqual(@as(u64, 11), try root_row.number(&.{"descendant_count"}));
            try std.testing.expectEqual(@as(u64, 1), try root_row.number(&.{"descendant_needs_you_count"}));
            try std.testing.expect((try root_row.number(&.{"subtree_state_change_at"})) >= (try root_row.number(&.{"state_change_at"})));
            try std.testing.expectEqual(@as(u64, 150), try root_row.number(&.{"state_change_at"}));
            try std.testing.expectEqual(@as(u64, 400), try root_row.number(&.{"subtree_state_change_at"}));
            var child_row = try testingListRow(&storage, &tmp, first.child.slice());
            defer child_row.deinit();
            try std.testing.expectEqual(@as(u64, 200), try child_row.number(&.{"state_change_at"}));
            try std.testing.expectEqual(@as(u64, 400), try child_row.number(&.{"subtree_state_change_at"}));
            try std.testing.expectEqual(@as(u64, 1), try child_row.number(&.{"descendant_count"}));
            try std.testing.expectEqual(@as(u64, 1), try child_row.number(&.{"descendant_needs_you_count"}));
            var used = std.atomic.Value(u64).init(0);
            var leaf_row = try testingListRow(&storage, &tmp, nested.child.slice());
            defer leaf_row.deinit();
            try std.testing.expectEqual(@as(u64, 400), try leaf_row.number(&.{"state_change_at"}));
            try std.testing.expectEqual(@as(u64, 400), try leaf_row.number(&.{"subtree_state_change_at"}));
            var samples: [5]u64 = undefined;
            for (&samples) |*sample| {
                var counter: store_testing.ReadWork = .{};
                try counter.begin(case, &storage);
                var measured = testingListRow(&storage, &tmp, root.slice()) catch |err| {
                    counter.cancel();
                    return err;
                };
                defer measured.deinit();
                sample.* = try counter.finish();
                try std.testing.expectEqual(@as(u64, 150), try measured.number(&.{"state_change_at"}));
                try std.testing.expectEqual(@as(u64, 400), try measured.number(&.{"subtree_state_change_at"}));
                try std.testing.expectEqual(@as(u64, 11), try measured.number(&.{"descendant_count"}));
                try std.testing.expectEqual(@as(u64, 1), try measured.number(&.{"descendant_needs_you_count"}));
                try std.testing.expect(sample.* > 0);
            }
            std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
            std.debug.print("list rollup three-level, eleven descendants ({s}, five warmed pages): min={d} median={d} max={d} {s}\n", .{ @tagName(case.engine), samples[0], samples[2], samples[4], switch (case.engine) {
                .sqlite => "SQLite VM steps",
                .mysql => "MySQL handler reads",
            } });

            const filter_root = try configureTestSession(&storage, "rollup-filter-root");
            const filter_child = try configureTestSession(&storage, "rollup-filter-child");
            const filter_leaf = try configureTestSession(&storage, "rollup-filter-leaf");
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ filter_root.slice(), filter_child.slice() });
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ filter_child.slice(), filter_leaf.slice() });
            var archive: protocol.SessionArchiveCommand = .{ .session = filter_child, .archived = true };
            try archive.key.set("rollup-filter-archive");
            try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
            try store_testing.exec(&storage, "UPDATE session SET created_at=CASE WHEN session_ref=?1 THEN 100 WHEN session_ref=?2 THEN 200 ELSE 300 END WHERE session_ref IN (?1,?2,?3)", .{ filter_root.slice(), filter_child.slice(), filter_leaf.slice() });
            try store_testing.exec(&storage, "UPDATE command SET stopped_at=200 WHERE session_ref=?1", .{filter_child.slice()});
            const end = try store_testing.queryU64(&storage, "SELECT created_seq FROM session WHERE session_ref=?1", .{filter_leaf.slice()});
            const ids = [3][]const u8{ filter_root.slice(), filter_child.slice(), filter_leaf.slice() };
            var other_workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const other_workspace = other_workspace_buffer[0..try tmp.dir.realPath(std.testing.io, &other_workspace_buffer)];
            const cases = [_]struct {
                filter: protocol.SessionArchiveFilter,
                scope: enum { any, matching, other } = .any,
                visible: [3]bool,
                own: [3]u64,
                subtree: [3]u64,
                descendants: [3]u64,
            }{
                .{ .filter = .active, .visible = .{ true, false, true }, .own = .{ 100, 0, 300 }, .subtree = .{ 100, 0, 300 }, .descendants = .{ 0, 0, 0 } },
                .{ .filter = .archived, .visible = .{ false, true, false }, .own = .{ 0, 200, 0 }, .subtree = .{ 0, 200, 0 }, .descendants = .{ 0, 0, 0 } },
                .{ .filter = .all, .visible = .{ true, true, true }, .own = .{ 100, 200, 300 }, .subtree = .{ 300, 300, 300 }, .descendants = .{ 2, 1, 0 } },
                .{ .filter = .all, .scope = .matching, .visible = .{ true, true, true }, .own = .{ 100, 200, 300 }, .subtree = .{ 300, 300, 300 }, .descendants = .{ 2, 1, 0 } },
                .{ .filter = .all, .scope = .other, .visible = .{ false, false, false }, .own = .{ 0, 0, 0 }, .subtree = .{ 0, 0, 0 }, .descendants = .{ 0, 0, 0 } },
            };
            for (cases) |filter_case| {
                var request: protocol.ListSessions = .{ .archive = filter_case.filter, .before = end + 1 };
                if (filter_case.scope != .any) {
                    request.workspace = .{};
                    try request.workspace.?.set(if (filter_case.scope == .matching) workspace else other_workspace);
                }
                const bytes = try testingSessionList(&storage, &tmp, request, &used, 103);
                defer std.testing.allocator.free(bytes);
                var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                defer parsed.deinit();
                const rows = parsed.value.object.get("sessions").?.array.items;
                var row_index: usize = 0;
                for (0..ids.len) |newest| {
                    const index = ids.len - 1 - newest;
                    const id = ids[index];
                    if (!filter_case.visible[index]) continue;
                    try std.testing.expect(row_index < rows.len);
                    const row = rows[row_index].object;
                    row_index += 1;
                    try std.testing.expectEqualStrings(id, row.get("reference").?.string);
                    try std.testing.expectEqual(filter_case.own[index], try std.fmt.parseInt(u64, row.get("state_change_at").?.string, 10));
                    try std.testing.expectEqual(filter_case.subtree[index], try std.fmt.parseInt(u64, row.get("subtree_state_change_at").?.string, 10));
                    try std.testing.expectEqual(filter_case.descendants[index], try std.fmt.parseInt(u64, row.get("descendant_count").?.string, 10));
                    try std.testing.expectEqual(@as(u64, 0), try std.fmt.parseInt(u64, row.get("descendant_needs_you_count").?.string, 10));
                }
                for (rows[row_index..]) |older| {
                    for (ids) |id| try std.testing.expect(!std.mem.eql(u8, id, older.object.get("reference").?.string));
                }
            }
        }
    }.run);
}

const session_work = @import("../../session_work.zig");

test "SL-6: a Session's one-statement work is its staged work, for every stage outcome" {
    try store_testing.forEachEngine(struct {
        const Shape = enum { idle, queued, live, awaiting, running, live_stopping, stopping_with_child, finished, finished_then_queued, stopped, stopped_then_queued, stopped_then_admitted, owed, resolved_plain, resolved_promoted_first, resolved_promoted_second, ended_with_approval };
        const now_ms: u64 = 4_000_000_000_000;

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Shape)) |shape| check(case, shape) catch |err| {
                std.debug.print("SL-6 shape {s}: {t}\n", .{ @tagName(shape), err });
                return err;
            };
        }

        fn check(case: *store_testing.Case, shape: Shape) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try setup(&storage, &tmp, shape);
            const compared = try shared_fixtures.compareWorkForTesting(&storage, session.slice());
            try compared.status;
            const created_at = try store_testing.queryU64(&storage, "SELECT created_at FROM session WHERE session_ref=?1", .{session.slice()});
            const work = try compared.staged.work(created_at, now_ms);
            const one = try compared.one.work(created_at, now_ms);
            try std.testing.expectEqualDeep(work, one);
            try std.testing.expectEqual(expectedKind(shape), std.meta.activeTag(work.state));
            if (shape == .ended_with_approval) {
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NULL AND authorized=0 AND background_position IS NOT NULL", .{}));
                try std.testing.expect(compared.staged.inputs.first_action != null);
            }
            try std.testing.expect(reached(shape, &compared.staged));
        }

        fn expectedKind(shape: Shape) session_work.Kind {
            return switch (shape) {
                .idle => .idle,
                .owed => .working,
                .resolved_plain, .resolved_promoted_first, .resolved_promoted_second => .pending,
                .queued, .finished_then_queued, .stopped_then_queued => .pending,
                .live => .working,
                .awaiting => .approval,
                .running => .tool,
                .live_stopping => .stopping,
                .stopping_with_child => .working,
                .finished => .finished,
                .stopped => .stopped,
                .stopped_then_admitted => .working,
                .ended_with_approval => .finished,
            };
        }

        fn reached(shape: Shape, staged: *const report_domain.WorkRead) bool {
            const turn = staged.inputs.latest;
            return switch (shape) {
                .idle => turn == null,
                .queued => staged.inputs.oldest_pending != null,
                .live => turn != null and turn.?.terminal == null and turn.?.actions.total == 0,
                .awaiting => staged.inputs.first_action != null and turn.?.actions.awaiting != 0,
                .running => turn.?.actions.oldest_running != null,
                .live_stopping => turn != null and turn.?.stopped_at != null,
                .stopping_with_child => turn != null and turn.?.stop_remaining,
                .finished => turn != null and turn.?.terminal != null,
                .finished_then_queued => staged.inputs.oldest_pending != null and turn != null,
                .stopped => staged.inputs.excluded != null,
                .stopped_then_queued => staged.inputs.oldest_pending != null,
                .stopped_then_admitted => turn != null and turn.?.terminal == null and staged.inputs.oldest_pending == null and staged.inputs.excluded == null,
                .ended_with_approval => turn != null and turn.?.terminal != null and staged.inputs.first_action != null,
                .owed => staged.inputs.owed_since != null,
                .resolved_plain, .resolved_promoted_first, .resolved_promoted_second => turn != null and turn.?.actions.total == 2 and turn.?.actions.latest_resolution_at != null,
            };
        }

        fn setup(storage: *Store, tmp: *std.testing.TmpDir, shape: Shape) !protocol.Bounded(protocol.max_session_bytes) {
            switch (shape) {
                .idle => return configureTestSession(storage, "sl6-idle"),
                .queued => {
                    const session = try configureTestSession(storage, "sl6-queued");
                    try submitTestMessage(storage, tmp, "sl6-queued-file", "sl6-queued-message", session.slice(), "queued");
                    return session;
                },
                .live => {
                    const session = try configureTestSessionAsk(storage, "sl6-live");
                    try submitTestMessage(storage, tmp, "sl6-live-file", "sl6-live-message", session.slice(), "propose");
                    _ = (try storage.admitNextModelAttempt(.{})).?;
                    return session;
                },
                .awaiting => return (try awaitingSession(storage, tmp, "sl6-awaiting")),
                .running => return shared_fixtures.TestingWorkShape.running.make(storage, tmp, "sl6-running"),
                .live_stopping => {
                    const session = try shared_fixtures.TestingWorkShape.running.make(storage, tmp, "sl6-stopping");
                    try stopForTesting(storage, session.slice(), "sl6-stopping-stop");
                    return session;
                },
                .stopping_with_child => {
                    const parent = try configureTestSessionAsk(storage, "sl6-parent");
                    try submitTestMessage(storage, tmp, "sl6-parent-file", "sl6-parent-message", parent.slice(), "propose");
                    _ = (try storage.admitNextModelAttempt(.{})).?;
                    const child = try configureTestSessionAsk(storage, "sl6-child");
                    try store_testing.attach(storage, parent.slice(), child.slice());
                    try submitTestMessage(storage, tmp, "sl6-child-file", "sl6-child-message", child.slice(), "work");
                    _ = (try storage.admitNextModelAttempt(.{})).?;
                    try store_testing.drainPeerMail(storage);
                    try stopForTesting(storage, parent.slice(), "sl6-parent-stop");
                    return parent;
                },
                .finished => return shared_fixtures.TestingWorkShape.finished.make(storage, tmp, "sl6-finished"),
                .finished_then_queued => {
                    const session = try shared_fixtures.TestingWorkShape.finished.make(storage, tmp, "sl6-finished-queued");
                    try submitTestMessage(storage, tmp, "sl6-finished-queued-file", "sl6-finished-queued-message", session.slice(), "queued after the end");
                    return session;
                },
                .stopped => return shared_fixtures.TestingWorkShape.stopped.make(storage, tmp, "sl6-stopped"),
                .stopped_then_queued => {
                    const session = try shared_fixtures.TestingWorkShape.stopped.make(storage, tmp, "sl6-stopped-queued");
                    try submitTestMessage(storage, tmp, "sl6-stopped-queued-file", "sl6-stopped-queued-message", session.slice(), "after the stop");
                    return session;
                },
                .resolved_plain, .resolved_promoted_first, .resolved_promoted_second => {
                    const session = try configureTestSessionAsk(storage, "sl6-resolved");
                    try submitTestMessage(storage, tmp, "sl6-resolved-file", "sl6-resolved-message", session.slice(), "propose");
                    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try shared_fixtures.settleTwoActionsForTesting(storage, tmp, binding, "sl6-resolved-calls");
                    const first = try store_testing.queryU64(storage, "SELECT min(action_id) FROM action_operation WHERE parent_operation_id=?1", .{binding.operation_id});
                    const last = try store_testing.queryU64(storage, "SELECT max(action_id) FROM action_operation WHERE parent_operation_id=?1", .{binding.operation_id});
                    const promoted: ?u64 = switch (shape) {
                        .resolved_promoted_first => first,
                        .resolved_promoted_second => last,
                        else => null,
                    };
                    if (promoted) |action_id| {
                        var command: @import("../../command_input.zig").ActionBackgroundCommand = .{ .session = session, .action_id = action_id };
                        try command.key.set("sl6-resolved-promote");
                        try std.testing.expect(storage.backgroundAction(.{ .command = &command }, .{}) == .accepted);
                    }
                    for ([_]u64{ first, last }, [_]u64{ 900, 400 }, [_][]const u8{ "sl6-resolved-first", "sl6-resolved-last" }) |action, at, key| {
                        var deny: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = action, .decision = .deny };
                        try deny.key.set(key);
                        try std.testing.expect(storage.decidePermission(&deny, .{}) == .accepted);
                        try store_testing.exec(storage, "UPDATE action_operation SET resolved_at=?1 WHERE action_id=?2", .{ at, action });
                    }
                    return session;
                },
                .stopped_then_admitted => {
                    const session = try shared_fixtures.TestingWorkShape.stopped.make(storage, tmp, "sl6-stopped-admitted");
                    try submitTestMessage(storage, tmp, "sl6-stopped-admitted-file", "sl6-stopped-admitted-message", session.slice(), "admitted after the stop");
                    _ = (try storage.admitNextModelAttempt(.{})).?;
                    return session;
                },
                .ended_with_approval => {
                    const session = try configureTestSessionAsk(storage, "sl6-ended-approval");
                    try submitTestMessage(storage, tmp, "sl6-ended-approval-file", "sl6-ended-approval-message", session.slice(), "propose");
                    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try settleCallsForTesting(storage, tmp, binding, "sl6-ended-approval-calls", &.{.{
                        .item_id = "sl6-ended-approval-item",
                        .name = "bash",
                        .encoded_call_id = "sl6-ended-approval-call",
                        .decoded_call_id = "sl6-ended-approval-call",
                        .encoded_arguments = "{\\\"description\\\":\\\"Review\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
                        .decoded_arguments = "{\"description\":\"Review\",\"cmd\":\"true\",\"timeout_ms\":null}",
                    }});
                    const action_id = try store_testing.queryU64(storage, "SELECT min(action_id) FROM action_operation WHERE parent_operation_id=?1", .{binding.operation_id});
                    var promotion: @import("../../command_input.zig").ActionBackgroundCommand = .{ .session = session, .action_id = action_id };
                    try promotion.key.set("sl6-ended-approval-background");
                    try std.testing.expect(storage.backgroundAction(.{ .command = &promotion }, .{}) == .accepted);
                    const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
                    try store_testing.settleAnswerTestTurn(storage, tmp, continuation, "sl6-ended-approval-answer", &answer);
                    return session;
                },
                .owed => {
                    const session = try configureTestSession(storage, "sl6-owed");
                    try store_testing.exec(storage, "UPDATE session SET obligation_since=?1 WHERE session_ref=?2", .{ @as(u64, 1), session.slice() });
                    return session;
                },
            }
        }

        fn awaitingSession(storage: *Store, tmp: *std.testing.TmpDir, comptime name: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
            return shared_fixtures.TestingWorkShape.awaiting.make(storage, tmp, name);
        }

        fn stopForTesting(storage: *Store, session: []const u8, key: []const u8) !void {
            var stop = try completeSessionStop(key, session);
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
        }
    }.run);
}

test "SL-8: a creator subtree's rollup is its descendants' own rows, for every work shape" {
    try store_testing.forEachEngine(struct {
        const Seen = struct { reference: change_ring.Id, state_change_at: u64, subtree_state_change_at: u64, descendants: u64, needs_you_descendants: u64, needs_you: bool };

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const root = try configureTestSession(&storage, "sl8-root");
            var children: [12]protocol.Bounded(protocol.max_session_bytes) = undefined;
            var count: usize = 0;
            children[count] = try running(&storage, &tmp, "sl8-running", false);
            count += 1;
            children[count] = try live(&storage, &tmp, "sl8-live");
            count += 1;
            children[count] = try shared_fixtures.TestingWorkShape.awaiting.make(&storage, &tmp, "sl8-awaiting");
            count += 1;
            children[count] = try retrying(&storage, &tmp, "sl8-retrying");
            count += 1;
            children[count] = try shared_fixtures.TestingWorkShape.finished.make(&storage, &tmp, "sl8-finished");
            count += 1;
            const stopped = try shared_fixtures.TestingWorkShape.stopped.make(&storage, &tmp, "sl8-stopped");
            children[count] = stopped;
            count += 1;
            children[count] = try shared_fixtures.TestingWorkShape.idle.make(&storage, &tmp, "sl8-idle");
            count += 1;
            const owed = try configureTestSession(&storage, "sl8-owed");
            try store_testing.exec(&storage, "UPDATE session SET obligation_since=?1 WHERE session_ref=?2", .{ @as(u64, 1), owed.slice() });
            children[count] = owed;
            count += 1;
            children[count] = try stoppingWithChild(&storage, &tmp);
            count += 1;
            children[count] = try running(&storage, &tmp, "sl8-stopping-queued", true);
            count += 1;
            for (children[0..count]) |*child| try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ root.slice(), child.slice() });
            const grandchild = try configureTestSession(&storage, "sl8-grandchild");
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ stopped.slice(), grandchild.slice() });

            var seen: [32]Seen = undefined;
            const rows = seen[0..try readAll(&storage, &tmp, &seen)];
            var descendants: [13][]const u8 = undefined;
            for (children[0..count], descendants[0..count]) |*child, *slot| slot.* = child.slice();
            descendants[count] = grandchild.slice();
            try expectRollup(rows, root.slice(), descendants[0 .. count + 1]);
            try expectRollup(rows, stopped.slice(), &.{grandchild.slice()});
            const root_row = find(rows, root.slice()).?;
            try std.testing.expect(root_row.needs_you_descendants != 0 and root_row.needs_you_descendants < root_row.descendants);
        }

        fn expectRollup(rows: []const Seen, reference: []const u8, descendants: []const []const u8) !void {
            const row = find(rows, reference) orelse return error.TestUnexpectedResult;
            var latest = row.state_change_at;
            var needs_you: u64 = 0;
            for (descendants) |descendant| {
                const own = find(rows, descendant) orelse return error.TestUnexpectedResult;
                latest = @max(latest, own.state_change_at);
                if (own.needs_you) needs_you += 1;
            }
            try std.testing.expectEqual(@as(u64, descendants.len), row.descendants);
            try std.testing.expectEqual(needs_you, row.needs_you_descendants);
            try std.testing.expectEqual(latest, row.subtree_state_change_at);
        }

        fn find(rows: []const Seen, reference: []const u8) ?*const Seen {
            for (rows) |*row| if (std.mem.eql(u8, &row.reference, reference)) return row;
            return null;
        }

        fn readAll(storage: *Store, tmp: *std.testing.TmpDir, seen: []Seen) !usize {
            var request: protocol.ListSessions = .{};
            var total: usize = 0;
            while (true) {
                var used = std.atomic.Value(u64).init(0);
                const bytes = try testingSessionList(storage, tmp, request, &used, 8);
                defer std.testing.allocator.free(bytes);
                var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                defer parsed.deinit();
                const object = parsed.value.object;
                for (object.get("sessions").?.array.items) |item| {
                    const row = item.object;
                    seen[total] = .{
                        .reference = row.get("reference").?.string[0..change_ring.id_bytes].*,
                        .state_change_at = try number(row, "state_change_at"),
                        .subtree_state_change_at = try number(row, "subtree_state_change_at"),
                        .descendants = try number(row, "descendant_count"),
                        .needs_you_descendants = try number(row, "descendant_needs_you_count"),
                        .needs_you = asksForDecision(row.get("work").?.object),
                    };
                    total += 1;
                }
                if (object.get("next").? != .object) return total;
                const next = object.get("next").?.object;
                request = .{ .before = try number(next, "before") };
            }
        }

        fn number(object: std.json.ObjectMap, name: []const u8) !u64 {
            return std.fmt.parseInt(u64, object.get(name).?.string, 10);
        }

        fn asksForDecision(work: std.json.ObjectMap) bool {
            if (work.get("actions").?.object.get("decide").? != .null) return true;
            const state = work.get("state").?.object;
            const kind = state.get("kind").?.string;
            if (std.mem.eql(u8, kind, "approval")) return true;
            return std.mem.eql(u8, kind, "tool") and !std.mem.eql(u8, state.get("approvals").?.string, "0");
        }

        fn running(storage: *Store, tmp: *std.testing.TmpDir, comptime name: []const u8, stop_queued: bool) !protocol.Bounded(protocol.max_session_bytes) {
            const session = try shared_fixtures.TestingWorkShape.awaiting.make(storage, tmp, name);
            const action = try store_testing.queryU64(storage, "SELECT min(action_id) FROM action_operation WHERE session_ref=?1", .{session.slice()});
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = action, .decision = .allow_once };
            try allow.key.set(name ++ "-allow");
            try allow.session.set(session.slice());
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            _ = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?;
            if (stop_queued) {
                var stop = try completeSessionStop(name ++ "-stop", session.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                try submitTestMessage(storage, tmp, name ++ "-queued-file", name ++ "-queued", session.slice(), "after the stop");
            }
            return session;
        }

        fn live(storage: *Store, tmp: *std.testing.TmpDir, comptime name: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
            const session = try configureTestSessionAsk(storage, name);
            try submitTestMessage(storage, tmp, name ++ "-file", name ++ "-message", session.slice(), "propose");
            _ = (try storage.admitNextModelAttempt(.{})).?;
            return session;
        }

        fn retrying(storage: *Store, tmp: *std.testing.TmpDir, comptime name: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
            const session = try configureTestSession(storage, name);
            try submitTestMessage(storage, tmp, name ++ "-file", name ++ "-message", session.slice(), "first");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(model, .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
            return session;
        }

        fn stoppingWithChild(storage: *Store, tmp: *std.testing.TmpDir) !protocol.Bounded(protocol.max_session_bytes) {
            const parent = try live(storage, tmp, "sl8-parent");
            const child = try configureTestSessionAsk(storage, "sl8-attached");
            try store_testing.attach(storage, parent.slice(), child.slice());
            try submitTestMessage(storage, tmp, "sl8-attached-file", "sl8-attached-message", child.slice(), "work");
            _ = (try storage.admitNextModelAttempt(.{})).?;
            try store_testing.drainPeerMail(storage);
            var stop = try completeSessionStop("sl8-parent-stop", parent.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            return parent;
        }
    }.run);
}

test "a session list keeps a healthy parent of a damaged child" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const child = try configureTestSession(&storage, "damaged-child");
            var key: [32]u8 = undefined;
            for (1..protocol.session_list_page_size) |index| _ = try configureTestSession(&storage, try std.fmt.bufPrint(&key, "damaged-filler-{d}", .{index}));
            const parent = try configureTestSession(&storage, "damaged-parent");
            try store_testing.exec(&storage, "UPDATE session SET creator_ref=?1 WHERE session_ref=?2", .{ parent.slice(), child.slice() });
            try submitTestMessage(&storage, &tmp, "damaged-child-input", "damaged-child-message", child.slice(), "q");
            _ = (try storage.admitModelAttempt(.message, .{})).?;
            try store_testing.handDelete(&storage, "DELETE FROM conversation_entry WHERE session_ref=?1", .{child.slice()});
            const listing = try TestingListing.read(&storage, &tmp, .{});
            try std.testing.expectEqual(protocol.session_list_page_size, listing.count);
            try std.testing.expectEqualStrings(parent.slice(), &listing.references[0]);
        }
    }.run);
}

test "a session list leaves out a session that holds another session's approval" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const healthy = try configureTestSessionAsk(&storage, "misplaced-healthy");
            const damaged = try configureTestSessionAsk(&storage, "misplaced-damaged");
            try submitTestMessage(&storage, &tmp, "misplaced-input", "misplaced-message", healthy.slice(), "propose");
            const proposing = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, proposing, "misplaced-calls", &.{
                .{ .item_id = "ask", .name = "bash", .encoded_call_id = "ask", .decoded_call_id = "ask", .encoded_arguments = "{\\\"description\\\":\\\"Ask\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Ask\",\"cmd\":\"true\",\"timeout_ms\":null}" },
            });
            try std.testing.expectEqual(@as(usize, 2), (try TestingListing.read(&storage, &tmp, .{})).count);
            try store_testing.handDelete(&storage, "UPDATE action_operation SET session_ref=?1 WHERE session_ref=?2", .{ damaged.slice(), healthy.slice() });
            const listing = try TestingListing.read(&storage, &tmp, .{});
            try std.testing.expectEqual(@as(usize, 1), listing.count);
            try std.testing.expectEqualStrings(healthy.slice(), &listing.references[0]);
        }
    }.run);
}

test "one list row bounds summary reads across completed calls and stops" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const bound: store_testing.WorkBound = switch (case.engine) {
                .sqlite => .{ .ceiling = 10_000, .allowance = 300 },
                .mysql => .{ .ceiling = 400, .allowance = 40 },
            };
            for (std.enums.values(store_testing.HistoryStats)) |stats| {
                const small = try measure(case, stats, 1);
                for ([_]usize{ 32, 512 }) |history| {
                    const large = try measure(case, stats, history);
                    try bound.check(case, stats, "one list row", small[0], large[0]);
                    try bound.check(case, stats, "one pending approval", small[1], large[1]);
                }
            }
        }

        fn measure(case: *store_testing.Case, stats: store_testing.HistoryStats, history: usize) ![2]u64 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "summary-config");
            try store_testing.HistoryStats.beforeSeed(&storage);
            defer store_testing.HistoryStats.restore(&storage);
            const start = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state", .{});
            const content = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT instructions_content_id FROM head_settings session", .{});
            const sequence = "WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<?1) ";
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO admission(admission_id,session_ref,command_key,turn_id,content_id,admission_position,admitted_at,source_kind) " ++ sequence ++
                "SELECT value,?2,value+1000000,value,?4,?3+4*(value-1),1,1 FROM sequence", .{ history, session.slice(), start, content });
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,attempt_ordinal,resolution_code,resolved_at,tool_set_id,context_window) " ++ sequence ++
                "SELECT value,value,?2,1,value,?3+4*(value-1),0,1,'tool_proposals',1,(SELECT coalesce(loaded_tool_set_id,tool_set_id) FROM session_revision WHERE session_ref=?2 ORDER BY revision DESC LIMIT 1),?4 FROM sequence", .{ history, session.slice(), start, @import("../../product_defaults.zig").unlisted_context_window });
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO action_operation(action_id,parent_operation_id,call_ordinal,session_ref,tool_kind,permission_revision,authorized,resolution_code,resolution_content_id,acceptance_position,resolved_at) " ++ sequence ++
                "SELECT value,value,0,?2,1,1,0,'denied',?4,?3+4*(value-1)+1,1 FROM sequence", .{ history, session.slice(), start, content });
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at) " ++ sequence ++
                "SELECT value,?2,value,value,value,'completed',?4,?3+4*(value-1)+2,1 FROM sequence", .{ history, session.slice(), start, content });
            try store_testing.exec(&storage, "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_kind,content_id,recorded_at) " ++
                "SELECT session_ref,admission_id,admission_position,1,turn_id,admission_id,source_kind,content_id,admitted_at FROM admission", .{});
            try store_testing.exec(&storage, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,session_ref,stop_position,admission_cutoff,action_cutoff,stopped_at,parent_caused) " ++ sequence ++
                "SELECT value+2000000,1,?2,zeroblob(32),1,'ok',1,0,value+2000000,?2,?3+4*(value-1)+3,value,value,1,0 FROM sequence", .{ history, session.slice(), start });
            try store_testing.exec(&storage, "UPDATE session_state SET next_position=next_position+4*?1", .{history});
            try store_testing.reloadIdentities(&storage);
            try stats.apply(&storage);
            const finished = try listSummaryReads(case, &storage, &tmp, session.slice(), null);
            try submitTestMessage(&storage, &tmp, "summary-file", "summary-message", session.slice(), "call");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const name = "summary";
            const call = [_]TestingCall{.{ .item_id = name ++ "-item", .name = "bash", .encoded_call_id = name ++ "-call", .decoded_call_id = name ++ "-call", .encoded_arguments = "{\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}" }};
            try settleCallsForTesting(&storage, &tmp, binding, "summary-metadata", &call);
            const action = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE resolved_at IS NULL AND authorized=0", .{});
            try stats.apply(&storage);
            return .{ finished, try listSummaryReads(case, &storage, &tmp, session.slice(), action) };
        }
    }.run);
}

fn listSummaryReads(case: *store_testing.Case, storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, action: ?u64) !u64 {
    if (case.engine == .mysql) {
        var warm = try testingListRow(storage, tmp, session);
        warm.deinit();
    }
    var counter: store_testing.ReadWork = .{};
    try counter.begin(case, storage);
    defer counter.cancel();
    var row = try testingListRow(storage, tmp, session);
    defer row.deinit();
    const work = try counter.finish();
    if (action) |expected| {
        try std.testing.expectEqual(expected, try row.number(&.{ "work", "first_action" }));
    } else {
        try std.testing.expectEqualStrings("finished", row.get(&.{ "work", "state", "kind" }).string);
        try std.testing.expect(row.get(&.{ "work", "first_action" }) == .null);
    }
    return work;
}

test "one pending approval stays bounded after background publications" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.TestingWorkShape.awaiting.make(&storage, &tmp, "published");
            const action = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE resolved_at IS NULL AND authorized=0", .{});
            const start = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state", .{});
            const content = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT instructions_content_id FROM head_settings session", .{});
            const bound: store_testing.WorkBound = switch (case.engine) {
                .sqlite => .{ .ceiling = 3000, .allowance = 300 },
                .mysql => .{ .ceiling = 400, .allowance = 40 },
            };
            var small: u64 = undefined;
            var previous: usize = 0;
            for ([_]usize{ 1, 32, 512, 5000 }) |count| {
                try store_testing.withoutForeignKeys(&storage, "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,source_kind,source_action_id) " ++
                    "WITH RECURSIVE digits(d) AS (SELECT 0 UNION ALL SELECT d+1 FROM digits WHERE d<99), series(n) AS (SELECT a.d*100+b.d+1 FROM digits a CROSS JOIN digits b) " ++
                    "SELECT n+100000,?1,n+200000,?2,?3+n-1,1,3,n+300000 FROM series WHERE n>?4 AND n<=?5", .{ session.slice(), content, start, previous, count });
                try store_testing.exec(&storage, "UPDATE session_state SET next_position=?1", .{start + count});
                previous = count;
                try store_testing.HistoryStats.analyzed.apply(&storage);
                const work = try listSummaryReads(case, &storage, &tmp, session.slice(), action);
                if (count == 1) small = work else try bound.check(case, .analyzed, "approval after background publications", small, work);
            }
        }
    }.run);
}

test "scoped pages seek by publication even when births run backwards" {
    const Check = struct {
        const Page = session_list_read_domain.workspace_list_page;

        fn run(case: *store_testing.Case) !void {
            for ([_]u64{ 64, 4096 }) |size| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                try store_testing.exec(&storage, "INSERT INTO session(session_ref,provider,revision,created_at,created_seq,birth_id) " ++
                    "WITH RECURSIVE digits(d) AS (SELECT 0 UNION ALL SELECT d+1 FROM digits WHERE d<63), series(n) AS (SELECT a.d*64+b.d+1 FROM digits a CROSS JOIN digits b) " ++
                    "SELECT 100000+n,'codex',1,1,n,?1+1-n FROM series WHERE n<=?1", .{size});
                const stride = size / 32;
                const dense = store_core.workspaceDigest("/dense");
                const sparse = store_core.workspaceDigest("/sparse");
                try store_testing.exec(&storage, "INSERT INTO session_origin(birth_id,created_seq,workspace,workspace_digest,workspace_key) " ++
                    "SELECT birth_id,created_seq,CASE WHEN created_seq%?1=0 THEN '/sparse' ELSE '/dense' END,CASE WHEN created_seq%?1=0 THEN ?2 ELSE ?3 END,CASE WHEN created_seq%?1=0 THEN ?1 ELSE 1 END FROM session", .{ stride, store_testing.Blob{ .bytes = &sparse }, store_testing.Blob{ .bytes = &dense } });
                for ([_]bool{ false, true }) |rare| {
                    for ([_]u64{ std.math.maxInt(i64), size / 2 }) |newest| {
                        const args: Page.Args = .{ .newest = newest, .digest = if (rare) sparse else dense, .workspace = if (rare) "/sparse" else "/dense", .archive = .active };
                        const keyed = try store_testing.scopedPageSeeks(&storage, args);
                        const entry = try store_core.enterFixture(storage.testingLane(), .none);
                        defer entry.release();
                        var reader: reads_domain.ReadAccess = .open(&entry);
                        defer reader.deinit();
                        var counter: store_testing.ReadWork = .{};
                        try counter.begin(case, &storage);
                        defer counter.cancel();
                        var page: @FieldType(session_list_read_domain.Scratch, "page") = .{};
                        reader.readEach(Page, args, protocol.session_list_page_size + 1, &page);
                        try reader.run();
                        const work = try counter.finish();
                        const limit: u64 = if (case.engine == .sqlite) 500 else 24;
                        errdefer std.debug.print("{s} size={d} {s} newest={d} seek={} work={d}\n", .{ @tagName(case.engine), size, args.workspace, newest, keyed, work });
                        try std.testing.expect(keyed);
                        try std.testing.expect(work > 0 and work <= limit);
                        try std.testing.expect(page.more);
                        try std.testing.expectEqual(page.refs.len, page.count);
                        var expected = @min(size, newest);
                        for (page.refs) |ref| {
                            while ((expected % stride == 0) != rare) expected -= 1;
                            try std.testing.expectEqual(100000 + expected, try std.fmt.parseInt(u64, &ref, 10));
                            expected -= 1;
                        }
                        try std.testing.expectEqual(expected + 1, page.last);
                    }
                }
            }
        }
    };
    try store_testing.forEachEngine(Check.run);
}
