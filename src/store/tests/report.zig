const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const testing_live = @import("../testing_live.zig");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const action_domain = @import("../domain/action.zig");
const reads_domain = @import("../domain/reads.zig");
const report_domain = @import("../domain/report.zig");
const session_report_read_domain = @import("../domain/session_report_read.zig");
const store_testing = @import("../testing.zig");
const skills_domain = @import("../domain/skills.zig");
const ActionSettlement = action_domain.ActionSettlement;
const ActionExecutionInput = action_domain.ActionExecutionInput;
const TestingAnswerPart = store_testing.TestingAnswerPart;
const answerTestTurn = store_testing.answerTestTurn;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCall = shared_fixtures.TestingCall;
const TestingReportReply = shared_fixtures.TestingReportReply;
const TestingWorkShape = shared_fixtures.TestingWorkShape;
const TwinRounds = shared_fixtures.TwinRounds;
const admitRetryForTesting = shared_fixtures.admitRetryForTesting;
const completeSessionStop = shared_fixtures.completeSessionStop;
const configureTestSessionAsk = shared_fixtures.configureTestSessionAsk;
const expectOneWork = shared_fixtures.expectOneWork;
const rejectedCallsForTesting = shared_fixtures.rejectedCallsForTesting;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const settleCallsForTestingWithFaults = shared_fixtures.settleCallsForTestingWithFaults;
const settleTwoActionsForTesting = shared_fixtures.settleTwoActionsForTesting;
const testingCaptureSessionReport = shared_fixtures.testingCaptureSessionReport;
const testingSessionList = shared_fixtures.testingSessionList;
const testingSessionReport = shared_fixtures.testingSessionReport;
const testingSessionReportWithProfile = shared_fixtures.testingSessionReportWithProfile;

test "Current recent messages span retry-only turns and preserve batch order" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "recent-config");
            var turns: [10]u64 = undefined;
            for (&turns, 0..) |*turn, i| {
                var key_buf: [32]u8 = undefined;
                const key = try std.fmt.bufPrint(&key_buf, "message-{d}", .{i});
                try submitTestMessage(&storage, &tmp, key, key, session.slice(), "input");
                if (i == 9) try submitTestMessage(&storage, &tmp, "last", "last", session.slice(), "batch");
                const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                turn.* = binding.turn_id;
                try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});
                if (i == 5 or i == 6) {
                    var retry: @import("../../command_input.zig").SessionRetryCommand = .{ .retry_offer = binding.turn_id };
                    try retry.session.set(session.slice());
                    try retry.key.set(if (i == 5) "retry-a" else "retry-b");
                    try std.testing.expect(storage.retrySession(&retry, .{}) == .accepted);
                    const retried = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                    try storage.settleModelAttemptFailure(retried, .{ .uncorrelated = "provider_http_422" }, .ordinary, .{});
                }
            }
            try submitTestMessage(&storage, &tmp, "active", "active", session.slice(), "active");
            _ = (try storage.admitModelAttempt(.message, .{})).?;
            const bytes = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
            defer std.testing.allocator.free(bytes);
            var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer report.deinit();
            const recent = report.value.object.get("recent_messages").?.array.items;
            try std.testing.expectEqual(10, recent.len);
            for (recent, 0..) |item, i| {
                var key_buf: [32]u8 = undefined;
                const key = if (i == 0) "last" else try std.fmt.bufPrint(&key_buf, "message-{d}", .{10 - i});
                try std.testing.expectEqualStrings(key, item.object.get("message").?.string);
                try std.testing.expectEqual(turns[@min(9, 10 - i)], try std.fmt.parseInt(u64, item.object.get("turn").?.string, 10));
                try std.testing.expectEqualStrings("provider_authentication_backend_failed", item.object.get("outcome").?.string);
            }
        }
    }.run);
}

test "Current and import reads bound work as local and unrelated history grow" {
    try store_testing.forEachEngine(struct {
        const Query = enum { recent, unresolved, kept, opening };

        const Subject = struct {
            session: []const u8,
            action: u64,
            covered: u64,
            survivor: u64,
            key: []const u8,
        };

        fn subject(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, action: u64, comptime prefix: []const u8) !Subject {
            var patch: wire_request.ConfigureCommand = .{};
            try patch.key.set(prefix ++ "-patch");
            try patch.session.set(session);
            patch.configuration.instructions = try shared_fixtures.testingBytesContent(tmp, prefix ++ "-instructions", "new instructions");
            defer patch.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
            const covered = prefix ++ "-covered";
            const survivor = prefix ++ "-survivor";
            try store_testing.submitTestMessageBound(storage, tmp, covered, covered, session, "before", .{
                .agents_md = &.{.{ .directory = "/repo", .text = "project guidance" }},
                .skills = &.{.{ .name = "demo", .bytes = "demo body" }},
            });
            try submitTestMessage(storage, tmp, survivor, survivor, session, "after");
            return .{
                .session = session,
                .action = action,
                .covered = try store_testing.queryU64(storage, "SELECT admission_id FROM admission WHERE command_key=?1", .{covered}),
                .survivor = try store_testing.queryU64(storage, "SELECT admission_id FROM admission WHERE command_key=?1", .{survivor}),
                .key = survivor,
            };
        }

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(store_testing.HistoryStats)) |stats| try check(case, stats);
        }

        fn check(case: *store_testing.Case, stats: store_testing.HistoryStats) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const fixed = try configureTestSession(&storage, "recent-fixed");
            const growing = try configureTestSession(&storage, "recent-growing");
            const args = "{\"description\":\"Run\",\"cmd\":\"true\",\"timeout_ms\":null}";
            const first_action = try shared_fixtures.proposeBash(&storage, &tmp, fixed.slice(), args);
            const other_action = try shared_fixtures.proposeBash(&storage, &tmp, growing.slice(), args);
            const subjects = [_]Subject{
                try subject(&storage, &tmp, fixed.slice(), first_action, "fixed"),
                try subject(&storage, &tmp, growing.slice(), other_action, "growing"),
            };
            try store_testing.HistoryStats.beforeSeed(&storage);
            defer store_testing.HistoryStats.restore(&storage);
            const bound: store_testing.WorkBound = switch (case.engine) {
                .sqlite => .{ .ceiling = 3000, .allowance = 400 },
                .mysql => .{ .ceiling = 160, .allowance = 48 },
            };
            try seed(&storage, fixed.slice(), 1000, 10);
            try seed(&storage, growing.slice(), 2000, 10);
            var previous: usize = 0;
            var first: [2][std.enums.values(Query).len]u64 = undefined;
            for ([_]usize{ 1, 32, 512 }) |n| {
                try seed(&storage, growing.slice(), 2010 + previous, n - previous);
                previous = n;
                try stats.apply(&storage);
                for (subjects, 0..) |item, i| {
                    for (std.enums.values(Query), 0..) |query, j| {
                        const cost = try measure(case, &storage, item, query, if (i == 0) 1010 else 2010 + n);
                        if (n == 1) first[i][j] = cost;
                        try bound.check(case, stats, @tagName(query), first[i][j], cost);
                    }
                }
            }
        }

        fn seed(storage: *Store, session: []const u8, start: usize, count: usize) !void {
            const sequence = "WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<?1) ";
            try store_testing.withoutForeignKeys(storage, "INSERT INTO admission(admission_id,session_ref,command_key,turn_id,content_id,admission_position,admitted_at,source_kind) " ++ sequence ++
                "SELECT ?3+value,?2,?3+value+1000000,?3+value,1,?3+value,1,1 FROM sequence", .{ count, session, start });
            try store_testing.withoutForeignKeys(storage, "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_position,outcome_at) " ++ sequence ++
                "SELECT ?3+value,?2,?3+value,?3+value,?3+value,'completed',?3+value,1 FROM sequence", .{ count, session, start });
            try store_testing.withoutForeignKeys(storage, "INSERT INTO action_operation(action_id,parent_operation_id,call_ordinal,session_ref,tool_kind,permission_revision,authorized,resolution_code,resolution_content_id,acceptance_position,resolved_at) " ++ sequence ++
                "SELECT ?3+value,?3+value,0,?2,1,1,0,'denied',1,?3+value,1 FROM sequence", .{ count, session, start });
        }

        fn measure(case: *store_testing.Case, storage: *Store, item: Subject, query: Query, last: usize) !u64 {
            const session = item.session;
            const entry = try store_core.enterFixture(storage.testingLane(), .none);
            defer entry.release();
            var a: reads_domain.ReadAccess = .open(&entry);
            defer a.deinit();
            var work: store_testing.ReadWork = .{};
            try work.begin(case, storage);
            defer work.cancel();
            switch (query) {
                .recent => {
                    const recent = session_report_read_domain.recent_messages;
                    var rows: struct {
                        decoded: recent.Row = undefined,
                        turns: [10]u64 = undefined,
                        count: usize = 0,

                        pub fn visit(self: *@This(), row: *const recent.Row) bool {
                            self.turns[self.count] = row.turn_id.get();
                            self.count += 1;
                            return true;
                        }
                    } = .{};
                    a.readEach(recent, .{ .session = session }, 10, &rows);
                    try a.run();
                    try std.testing.expectEqual(10, rows.count);
                    for (rows.turns, 0..) |turn, i| try std.testing.expectEqual(last - i, turn);
                },
                .unresolved => {
                    const unresolved = session_report_read_domain.unresolved_actions;
                    var rows: struct {
                        decoded: unresolved.Row = undefined,
                        action: ?u64 = null,

                        pub fn visit(self: *@This(), row: *const unresolved.Row) bool {
                            self.action = row.action_id.get();
                            return true;
                        }
                    } = .{};
                    a.readEach(unresolved, .{ .session = session }, 1, &rows);
                    try a.run();
                    try std.testing.expectEqual(item.action, rows.action.?);
                },
                .kept => {
                    const kept = @import("../domain/import_open.zig").kept_item;
                    var result: kept.Result = undefined;
                    a.read(kept, .{ .session = session, .first_kept = 1, .key = item.key }, &result);
                    try a.run();
                    try std.testing.expectEqual(1, result.covered);
                    try std.testing.expectEqual(item.covered, result.cutoff.?.get());
                    try std.testing.expectEqual(item.survivor, result.next.?.get());
                    try std.testing.expectEqual(1, result.skills);
                    try std.testing.expectEqual("before".len, result.message_bytes);
                    try std.testing.expectEqual("demo body".len, result.skill_bytes);
                },
                .opening => {
                    const opening = @import("../domain/model_admission.zig").imported_opening;
                    var result: opening.Result = undefined;
                    a.read(opening, .{ .session = session, .tool_set_id = 1 }, &result);
                    try a.run();
                    try std.testing.expectEqual(last, result.?.last_admission.?.get());
                    try std.testing.expectEqual(2, result.?.queued);
                    try std.testing.expectEqual(item.covered, result.?.first_queued.?.get());
                    try std.testing.expectEqual(item.survivor, result.?.last_queued.?.get());
                    try std.testing.expectEqual(1, result.?.instructions);
                    try std.testing.expectEqual(1, result.?.agents_md);
                    try std.testing.expectEqual("new instructions".len, result.?.instructions_bytes);
                    try std.testing.expectEqual("project guidance".len, result.?.agents_md_bytes);
                    try std.testing.expectEqual(1, result.?.skills);
                    try std.testing.expectEqual("demo body".len, result.?.skill_bytes);
                    try std.testing.expectEqual("beforeafter".len, result.?.message_bytes);
                },
            }
            return work.finish();
        }
    }.run);
}

test "Current excludes history while Full exposes exact closed Session inventory" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "profile-config");

            const current = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current);
            defer std.testing.allocator.free(current);
            try std.testing.expect(std.mem.indexOf(u8, current, "\"profile\":\"current\"") != null);
            var parsed_current = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, current, .{});
            defer parsed_current.deinit();
            try std.testing.expect(parsed_current.value.object.get("full") == null);
            try std.testing.expectEqualStrings("full", parsed_current.value.object.get("delta").?.string);
            try std.testing.expect(parsed_current.value.object.get("since").? == .null);

            const text = try std.testing.allocator.alloc(u8, 64 * 1024);
            defer std.testing.allocator.free(text);
            @memset(text, 1);
            try submitTestMessage(&storage, &tmp, "profile-message", "profile-message", session.slice(), text);
            _ = (try storage.admitNextModelAttempt(.{})).?;
            const full = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 512 * 1024, .full);
            defer std.testing.allocator.free(full);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, full, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings("full", parsed.value.object.get("profile").?.string);
            const inventory = parsed.value.object.get("full").?.object;
            inline for (.{ "session_revisions", "messages", "conversation", "turns", "model_operations", "tool_calls", "actions", "permission_decisions", "session_stops", "model_interruptions", "tool_results" }) |name| {
                try std.testing.expect(inventory.get(name) != null);
            }
            try std.testing.expectEqualStrings(text, inventory.get("messages").?.array.items[0].object.get("content").?.object.get("text").?.string);
            const conversation_content = inventory.get("conversation").?.array.items[0].object.get("content").?.object;
            try std.testing.expectEqualStrings("65536", conversation_content.get("bytes").?.string);
            const digest = protocol.contentDigest(text);
            try std.testing.expectEqualStrings(&std.fmt.bytesToHex(digest, .lower), conversation_content.get("sha256").?.string);
            try std.testing.expect(conversation_content.get("text") == null);
        }
    }.run);
}

test "a first Message whose content a database team deleted reads as unavailable in the reports and the list" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "gone-first");
            try submitTestMessage(&storage, &tmp, "gone-first-a", "gone-first-a", session.slice(), "deleted words");
            try submitTestMessage(&storage, &tmp, "gone-first-b", "gone-first-b", session.slice(), "kept words");
            _ = (try storage.admitNextModelAttempt(.{})).?;
            var before: [3][]u8 = undefined;
            try read(&storage, &tmp, session.slice(), &before, 1);
            defer for (before) |bytes| std.testing.allocator.free(bytes);
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=(SELECT content_id FROM admission WHERE session_ref=?1 ORDER BY admission_id LIMIT 1)", .{session.slice()});
            var after: [3][]u8 = undefined;
            try read(&storage, &tmp, session.slice(), &after, 2);
            defer for (after) |bytes| std.testing.allocator.free(bytes);
            try std.testing.expect(!storage.isFenced());
            const digest = std.fmt.bytesToHex(protocol.contentDigest("deleted words"), .lower);
            const reference = "{\"type\":\"text\",\"bytes\":\"13\",\"sha256\":\"" ++ digest ++ "\"";
            const unavailable = "{\"type\":\"unavailable\"}";
            for (before, after, [_]usize{ 1, 1, 3 }) |was, now, count| {
                const estimate = "\"context_estimate\":\"";
                const estimated = if (std.mem.indexOf(u8, was, estimate) != null) re: {
                    const old = quoted(was, estimate);
                    const new = quoted(now, estimate);
                    try std.testing.expect(try std.fmt.parseInt(u64, new[estimate.len..], 10) < try std.fmt.parseInt(u64, old[estimate.len..], 10));
                    break :re try std.mem.replaceOwned(u8, std.testing.allocator, was, old, new);
                } else try std.testing.allocator.dupe(u8, was);
                defer std.testing.allocator.free(estimated);
                const inline_text = try std.mem.replaceOwned(u8, std.testing.allocator, estimated, reference ++ ",\"text\":\"deleted words\"}", unavailable);
                defer std.testing.allocator.free(inline_text);
                const expected = try std.mem.replaceOwned(u8, std.testing.allocator, inline_text, reference ++ "}", unavailable);
                defer std.testing.allocator.free(expected);
                try std.testing.expectEqual(count, std.mem.count(u8, expected, unavailable));
                try std.testing.expectEqualStrings(expected, now);
            }
        }

        fn quoted(json: []const u8, comptime key: []const u8) []const u8 {
            const at = std.mem.indexOf(u8, json, key).?;
            return json[at .. at + key.len + std.mem.indexOfScalar(u8, json[at + key.len ..], '"').?];
        }

        fn read(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, out: *[3][]u8, request: u64) !void {
            var used = std.atomic.Value(u64).init(0);
            out[0] = try testingSessionReport(storage, tmp, session, 1024 * 1024);
            errdefer std.testing.allocator.free(out[0]);
            out[1] = try testingSessionList(storage, tmp, .{}, &used, request);
            errdefer std.testing.allocator.free(out[1]);
            out[2] = try testingSessionReportWithProfile(storage, tmp, session, 1024 * 1024, .full);
        }
    }.run);
}

test "the full report reads Conversation entries other than Messages whose content a database team deleted as unavailable" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "gone-entries");
            const text = "question /demo";
            var message = try store_testing.completeMessage("gone-entries-one", session.slice(), try tmp.dir.createFile(std.testing.io, "gone-entries-one", .{ .read = true }), text);
            try message.text.file.?.writeStreamingAll(std.testing.io, text);
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            const capture: skills_domain.MessageCapture = .{ .bound = .{
                .skills = &.{.{ .name = "demo", .bytes = "demo body" }},
                .agents_md = &.{.{ .directory = "/repo", .text = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>" }},
            } };
            try std.testing.expect(storage.submitMessageCapturedSkills(&message, null, null, &capture, .{}) == .accepted);
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const items = [_][]const u8{
                "{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"the output\",\"n\":0}]}",
                "{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\",\"n\":0}]}",
            };
            try store_testing.settleItemsForTesting(&storage, &tmp, binding, &items, "answer");
            const before = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(before);
            const deleted = [_][]const u8{ "the output", "demo body", capture.bound.agents_md[0].text };
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id IN (" ++ store_testing.served_content.ids ++ " WHERE e.session_ref=?1 AND e.entry_kind IN (3,4,5)) " ++
                "AND content_id NOT IN (SELECT outcome_content_id FROM turn WHERE outcome_content_id IS NOT NULL)", .{session.slice()});
            try std.testing.expectEqual(@as(u64, deleted.len), try store_testing.queryU64(&storage, "SELECT count(*) FROM " ++ store_testing.served_content.entries ++ " LEFT JOIN content c ON c.content_id=" ++ store_testing.served_content.id ++ " WHERE e.session_ref=?1 AND c.content_id IS NULL", .{session.slice()}));
            const after = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(after);
            try std.testing.expect(!storage.isFenced());

            const estimate = "\"context_estimate\":\"";
            const old = quoted(before, estimate);
            const new = quoted(after, estimate);
            try std.testing.expect(try std.fmt.parseInt(u64, new[estimate.len..], 10) < try std.fmt.parseInt(u64, old[estimate.len..], 10));
            var expected = try std.mem.replaceOwned(u8, std.testing.allocator, before, old, new);
            defer std.testing.allocator.free(expected);
            for (deleted) |bytes| {
                const digest = std.fmt.bytesToHex(protocol.contentDigest(bytes), .lower);
                var length: [20]u8 = undefined;
                const reference = try std.fmt.bufPrint(&length, "{d}", .{bytes.len});
                const stored = try std.mem.concat(std.testing.allocator, u8, &.{ "{\"type\":\"text\",\"bytes\":\"", reference, "\",\"sha256\":\"", &digest, "\"}" });
                defer std.testing.allocator.free(stored);
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, expected, stored));
                const next = try std.mem.replaceOwned(u8, std.testing.allocator, expected, stored, "{\"type\":\"unavailable\"}");
                std.testing.allocator.free(expected);
                expected = next;
            }
            try std.testing.expectEqual(deleted.len, std.mem.count(u8, after, "{\"type\":\"unavailable\"}"));
            try std.testing.expectEqualStrings(expected, after);
        }

        fn quoted(json: []const u8, comptime key: []const u8) []const u8 {
            const at = std.mem.indexOf(u8, json, key).?;
            return json[at .. at + key.len + std.mem.indexOfScalar(u8, json[at + key.len ..], '"').?];
        }
    }.run);
}

test "every Conversation entry kind reads deleted content as unavailable in the full report and answers SessionDamaged on private content without fencing" {
    try store_testing.forEachEngine(struct {
        const agents_md = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>";
        const Damage = enum { deleted, private };
        const cases = [_]struct { kind: u64, damage: Damage, bytes: []const u8 = "", estimated: bool = true }{
            .{ .kind = 1, .damage = .deleted, .bytes = "question /demo" },
            .{ .kind = 2, .damage = .deleted, .bytes = "be brief" },
            .{ .kind = 3, .damage = .deleted, .bytes = "the output", .estimated = false },
            .{ .kind = 4, .damage = .deleted, .bytes = "demo body" },
            .{ .kind = 5, .damage = .deleted, .bytes = agents_md },
            .{ .kind = 1, .damage = .private },
            .{ .kind = 2, .damage = .private },
            .{ .kind = 3, .damage = .private },
            .{ .kind = 4, .damage = .private },
            .{ .kind = 5, .damage = .private },
        };

        fn run(case: *store_testing.Case) !void {
            for (cases) |entry| damaged(case, entry.kind, entry.damage, entry.bytes, entry.estimated) catch |err| {
                std.debug.print("entry kind {d} with {s} content\n", .{ entry.kind, @tagName(entry.damage) });
                return err;
            };
        }

        fn damaged(case: *store_testing.Case, kind: u64, damage: Damage, bytes: []const u8, estimated: bool) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "damaged-entry");
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var update = try store_testing.completeConfiguration("damaged-entry-instructions", session.slice(), try store_testing.canonicalCwd(std.testing.io, &workspace), "model-a");
            const instructions = "be brief";
            update.configuration.instructions = .{ .state = .value, .borrowed = instructions.ptr, .length = instructions.len, .digest = protocol.contentDigest(instructions) };
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            const text = "question /demo";
            var message = try store_testing.completeMessage("damaged-entry-one", session.slice(), try tmp.dir.createFile(std.testing.io, "damaged-entry-one", .{ .read = true }), text);
            try message.text.file.?.writeStreamingAll(std.testing.io, text);
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            const capture: skills_domain.MessageCapture = .{ .bound = .{
                .skills = &.{.{ .name = "demo", .bytes = "demo body" }},
                .agents_md = &.{.{ .directory = "/repo", .text = agents_md }},
            } };
            try std.testing.expect(storage.submitMessageCapturedSkills(&message, null, null, &capture, .{}) == .accepted);
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const items = [_][]const u8{
                "{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"the output\",\"n\":0}]}",
                "{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\",\"n\":0}]}",
            };
            try store_testing.settleItemsForTesting(&storage, &tmp, binding, &items, "answer");
            const before = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(before);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM " ++ store_testing.served_content.entries ++ " WHERE e.session_ref=?1 AND e.entry_kind=?2 " ++
                "AND " ++ store_testing.served_content.id ++ " NOT IN (SELECT outcome_content_id FROM turn WHERE outcome_content_id IS NOT NULL)", .{ session.slice(), kind }));
            switch (damage) {
                .private => {
                    try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id IN (" ++ store_testing.served_content.ids ++ " WHERE e.session_ref=?1 AND e.entry_kind=?2) " ++
                        "AND content_id NOT IN (SELECT outcome_content_id FROM turn WHERE outcome_content_id IS NOT NULL)", .{ session.slice(), kind });
                    try std.testing.expectError(error.SessionDamaged, testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full));
                    try std.testing.expect(!storage.isFenced());
                },
                .deleted => {
                    try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id IN (" ++ store_testing.served_content.ids ++ " WHERE e.session_ref=?1 AND e.entry_kind=?2) " ++
                        "AND content_id NOT IN (SELECT outcome_content_id FROM turn WHERE outcome_content_id IS NOT NULL)", .{ session.slice(), kind });
                    const after = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
                    defer std.testing.allocator.free(after);
                    try std.testing.expect(!storage.isFenced());

                    const estimate = "\"context_estimate\":\"";
                    const old = quoted(before, estimate);
                    const new = quoted(after, estimate);
                    const dropped = try std.fmt.parseInt(u64, new[estimate.len..], 10) < try std.fmt.parseInt(u64, old[estimate.len..], 10);
                    try std.testing.expectEqual(estimated, dropped);
                    const reestimated = try std.mem.replaceOwned(u8, std.testing.allocator, before, old, new);
                    defer std.testing.allocator.free(reestimated);
                    const digest = std.fmt.bytesToHex(protocol.contentDigest(bytes), .lower);
                    var length: [20]u8 = undefined;
                    const reference = try std.mem.concat(std.testing.allocator, u8, &.{ "{\"type\":\"text\",\"bytes\":\"", try std.fmt.bufPrint(&length, "{d}", .{bytes.len}), "\",\"sha256\":\"", &digest, "\"" });
                    defer std.testing.allocator.free(reference);
                    const with_text = try std.mem.concat(std.testing.allocator, u8, &.{ reference, ",\"text\":\"", bytes, "\"}" });
                    defer std.testing.allocator.free(with_text);
                    const stored = try std.mem.concat(std.testing.allocator, u8, &.{ reference, "}" });
                    defer std.testing.allocator.free(stored);
                    const unavailable = "{\"type\":\"unavailable\"}";
                    try std.testing.expect(std.mem.count(u8, reestimated, stored) >= 1);
                    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, reestimated, unavailable));
                    const inline_text = try std.mem.replaceOwned(u8, std.testing.allocator, reestimated, with_text, unavailable);
                    defer std.testing.allocator.free(inline_text);
                    const expected = try std.mem.replaceOwned(u8, std.testing.allocator, inline_text, stored, unavailable);
                    defer std.testing.allocator.free(expected);
                    try std.testing.expectEqualStrings(expected, after);
                },
            }
        }

        fn quoted(json: []const u8, comptime key: []const u8) []const u8 {
            const at = std.mem.indexOf(u8, json, key).?;
            return json[at .. at + key.len + std.mem.indexOfScalar(u8, json[at + key.len ..], '"').?];
        }
    }.run);
}

test "deleted Session instructions and output schema read as unavailable in every report profile and private ones answer SessionDamaged without fencing" {
    try store_testing.forEachEngine(struct {
        const earlier = "first rules";
        const instructions = "second rules";
        const schema = "{}";
        const Damage = enum { deleted, private };
        const Target = struct { bytes: []const u8, lookup: [:0]const u8, current: bool };
        const targets = [_]Target{
            .{ .bytes = instructions, .lookup = store_testing.head_settings ++ "SELECT instructions_content_id FROM head_settings session WHERE session_ref=?1", .current = true },
            .{ .bytes = schema, .lookup = store_testing.head_settings ++ "SELECT output_schema_content_id FROM head_settings session WHERE session_ref=?1", .current = true },
            .{ .bytes = earlier, .lookup = "SELECT instructions_content_id FROM session_revision WHERE session_ref=?1 AND revision=1", .current = false },
        };

        fn run(case: *store_testing.Case) !void {
            inline for (targets) |target| for ([_]Damage{ .deleted, .private }) |damage| for ([_]protocol.ReportProfile{ .current, .full }) |profile| {
                damaged(case, target, damage, profile) catch |err| {
                    std.debug.print("{s} {s} in the {s} report\n", .{ target.bytes, @tagName(damage), @tagName(profile) });
                    return err;
                };
            };
        }

        fn configure(storage: *Store, key: []const u8, session: []const u8, rules: []const u8, output_schema: ?[]const u8) !protocol.Bounded(protocol.max_session_bytes) {
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var command = try store_testing.completeConfiguration(key, session, try store_testing.canonicalCwd(std.testing.io, &workspace), "model-a");
            command.configuration.instructions = .{ .state = .value, .borrowed = rules.ptr, .length = rules.len, .digest = protocol.contentDigest(rules) };
            if (output_schema) |bytes| command.configuration.output_schema = .{ .state = .value, .borrowed = bytes.ptr, .length = bytes.len, .digest = protocol.contentDigest(bytes) };
            const reply = try storage.configure(&command, .{});
            try std.testing.expect(reply == .accepted);
            return reply.accepted.session;
        }

        fn damaged(case: *store_testing.Case, comptime target: Target, damage: Damage, profile: protocol.ReportProfile) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configure(&storage, "damaged-settings-first", "", earlier, null);
            _ = try configure(&storage, "damaged-settings-second", session.slice(), instructions, schema);
            const before = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, profile);
            defer std.testing.allocator.free(before);
            const content_id = try store_testing.queryU64(&storage, target.lookup, .{session.slice()});
            const shown = profile == .full or target.current;
            switch (damage) {
                .private => {
                    try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{content_id});
                    if (shown) {
                        try std.testing.expectError(error.SessionDamaged, testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, profile));
                        try std.testing.expect(!storage.isFenced());
                        return;
                    }
                    const after = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, profile);
                    defer std.testing.allocator.free(after);
                    try std.testing.expect(!storage.isFenced());
                    try std.testing.expectEqualStrings(before, after);
                },
                .deleted => {
                    try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
                    const after = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, profile);
                    defer std.testing.allocator.free(after);
                    try std.testing.expect(!storage.isFenced());
                    const digest = std.fmt.bytesToHex(protocol.contentDigest(target.bytes), .lower);
                    const reference = std.fmt.comptimePrint("{{\"type\":\"text\",\"bytes\":\"{d}\",\"sha256\":\"", .{target.bytes.len});
                    const with_text = try std.mem.concat(std.testing.allocator, u8, &.{ reference, &digest, "\",\"text\":\"" ++ target.bytes ++ "\"}" });
                    defer std.testing.allocator.free(with_text);
                    const stored = try std.mem.concat(std.testing.allocator, u8, &.{ reference, &digest, "\"}" });
                    defer std.testing.allocator.free(stored);
                    const unavailable = "{\"type\":\"unavailable\"}";
                    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, before, unavailable));
                    try std.testing.expectEqual(@as(usize, if (profile == .full) 1 else 0), std.mem.count(u8, before, with_text));
                    try std.testing.expectEqual(@as(usize, if (target.current) 1 else 0), std.mem.count(u8, before, stored));
                    const inline_text = try std.mem.replaceOwned(u8, std.testing.allocator, before, with_text, unavailable);
                    defer std.testing.allocator.free(inline_text);
                    const expected = try std.mem.replaceOwned(u8, std.testing.allocator, inline_text, stored, unavailable);
                    defer std.testing.allocator.free(expected);
                    try std.testing.expect(shown != std.mem.eql(u8, before, expected));
                    try std.testing.expectEqualStrings(expected, after);
                },
            }
        }
    }.run);
}

test "a deleted Turn answer reads as unavailable in every report profile and a private one answers SessionDamaged without fencing" {
    try store_testing.forEachEngine(struct {
        const Damage = enum { deleted, private };

        fn run(case: *store_testing.Case) !void {
            for ([_]Damage{ .deleted, .private }) |damage| for ([_]protocol.ReportProfile{ .current, .full }) |profile| {
                damaged(case, damage, profile) catch |err| {
                    std.debug.print("{s} answer in the {s} report\n", .{ @tagName(damage), @tagName(profile) });
                    return err;
                };
            };
        }

        fn damaged(case: *store_testing.Case, damage: Damage, profile: protocol.ReportProfile) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "damaged-answer");
            try submitTestMessage(&storage, &tmp, "damaged-answer-message", "damaged-answer-message", session.slice(), "question");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const items = [_][]const u8{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\",\"n\":0}]}"};
            try store_testing.settleItemsForTesting(&storage, &tmp, binding, &items, "answer");
            const before = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, profile);
            defer std.testing.allocator.free(before);
            const content_id = try store_testing.queryU64(&storage, "SELECT outcome_content_id FROM turn WHERE turn_id=1", .{});
            switch (damage) {
                .private => {
                    try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{content_id});
                    try std.testing.expectError(error.SessionDamaged, testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, profile));
                    try std.testing.expect(!storage.isFenced());
                },
                .deleted => {
                    try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
                    const after = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, profile);
                    defer std.testing.allocator.free(after);
                    try std.testing.expect(!storage.isFenced());
                    const reference = "{\"type\":\"text\",\"bytes\":\"6\",\"sha256\":\"" ++ std.fmt.bytesToHex(protocol.contentDigest("answer"), .lower) ++ "\"";
                    const stored = reference ++ "}";
                    const with_text = reference ++ ",\"text\":\"answer\"}";
                    const unavailable = "{\"type\":\"unavailable\"}";
                    try std.testing.expectEqual(@as(usize, if (profile == .full) 4 else 1), std.mem.count(u8, before, stored));
                    try std.testing.expectEqual(@as(usize, if (profile == .full) 1 else 0), std.mem.count(u8, before, with_text));
                    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, before, unavailable));
                    const inline_text = try std.mem.replaceOwned(u8, std.testing.allocator, before, with_text, unavailable);
                    defer std.testing.allocator.free(inline_text);
                    const expected = try std.mem.replaceOwned(u8, std.testing.allocator, inline_text, stored, unavailable);
                    defer std.testing.allocator.free(expected);
                    try std.testing.expectEqualStrings(expected, after);
                },
            }
        }
    }.run);
}

test "Current preserves empty Message identity across queue, active Turn and history" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "empty-key-config");
            try submitTestMessage(&storage, &tmp, "empty-key-file", "", session.slice(), "input");
            try std.testing.expectEqual(protocol.MessageProgressStatus.runnable, (try store_testing.observeCommandForTesting(&storage, "")).kind.message.?.work.?.state.progress().?);
            {
                const bytes = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
                defer std.testing.allocator.free(bytes);
                var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                defer report.deinit();
                try std.testing.expectEqualStrings("", report.value.object.get("selected_message").?.string);
            }
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(protocol.MessageProgressStatus.in_flight, (try store_testing.observeCommandForTesting(&storage, "")).kind.message.?.work.?.state.progress().?);
            {
                const bytes = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
                defer std.testing.allocator.free(bytes);
                var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                defer report.deinit();
                try std.testing.expectEqualStrings("", report.value.object.get("selected_message").?.string);
            }
            try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_http_422" }, .ordinary, .{});
            try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "")).kind.message.?.work == null);
            try submitTestMessage(&storage, &tmp, "after-empty-file", "after-empty", session.slice(), "next");
            {
                const bytes = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
                defer std.testing.allocator.free(bytes);
                var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                defer report.deinit();
                try std.testing.expectEqualStrings("after-empty", report.value.object.get("selected_message").?.string);
                try std.testing.expectEqualStrings("", report.value.object.get("recent_messages").?.array.items[0].object.get("message").?.string);
            }
        }
    }.run);
}

test "Full preserves rejected model interruption targets as canonical u64 text" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "interrupt-report-config");

            const targets = [_]struct { key: []const u8, turn: u64, operation: u64 }{
                .{ .key = "zero-turn", .turn = 0, .operation = 1 },
                .{ .key = "zero-operation", .turn = 1, .operation = 0 },
                .{ .key = "wide-targets", .turn = @as(u64, std.math.maxInt(i64)) + 1, .operation = std.math.maxInt(u64) },
            };
            for (targets) |target| {
                var command: protocol.ModelInterruptionCommand = .{ .turn_id = target.turn, .operation_id = target.operation };
                try command.key.set(target.key);
                try command.session.set(session.slice());
                const rejected = storage.interruptModel(&command, .{});
                try std.testing.expect(rejected == .rejected);
                try std.testing.expectEqual(protocol.ModelInterruptionRejection.invalid_target, rejected.rejected.code);
                const replay = storage.interruptModel(&command, .{});
                try std.testing.expect(replay == .rejected);
                try std.testing.expect(replay.rejected.replayed);
            }

            const full = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(full);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, full, .{});
            defer parsed.deinit();
            const interruptions = parsed.value.object.get("full").?.object.get("model_interruptions").?.array.items;
            try std.testing.expectEqual(targets.len, interruptions.len);
            for (targets, interruptions) |target, interruption| {
                const object = interruption.object;
                try std.testing.expectEqualStrings(target.key, object.get("command_key").?.string);
                try std.testing.expectEqualStrings("rejected", object.get("status").?.string);
                try std.testing.expectEqualStrings("invalid_target", object.get("code").?.string);
                var expected_turn: [20]u8 = undefined;
                try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_turn, "{d}", .{target.turn}), object.get("turn").?.string);
                var expected_operation: [20]u8 = undefined;
                try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_operation, "{d}", .{target.operation}), object.get("operation").?.string);
            }
            try std.testing.expect(!storage.isFenced());
            try std.testing.expect((try storage.inspectSessionForTesting(session.slice())).found);
        }
    }.run);
}

test "work uses the latest Resolution position across foreground and background Actions when clocks step backward" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]?usize{ null, 0, 1 }) |promoted| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSessionAsk(&storage, "resolution-config");
                try submitTestMessage(&storage, &tmp, "resolution-file", "resolution-message", session.slice(), "propose");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleTwoActionsForTesting(&storage, &tmp, binding, "resolution-calls");
                const first = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation WHERE parent_operation_id=?1", .{binding.operation_id});
                const last = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation WHERE parent_operation_id=?1", .{binding.operation_id});
                const actions = [_]u64{ first, last };
                var fulfillments = [_]?u64{ null, null };
                var finals = [_]?u64{ null, null };
                if (promoted) |index| {
                    var command: @import("../../command_input.zig").ActionBackgroundCommand = .{ .session = session, .action_id = actions[index] };
                    try command.key.set("resolution-promote");

                    const accepted = storage.backgroundAction(.{ .command = &command }, .{});
                    try std.testing.expect(accepted == .accepted);
                    fulfillments[index] = accepted.accepted.selection.position;
                }
                for (actions, [_]u64{ 900, 400 }, [_][]const u8{ "resolution-first", "resolution-last" }, 0..) |action, at, key, index| {
                    var deny: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = action, .decision = .deny };
                    try deny.key.set(key);
                    try std.testing.expect(storage.decidePermission(&deny, .{}) == .accepted);
                    finals[index] = try store_testing.queryU64(&storage, "SELECT acceptance_position FROM action_operation WHERE action_id=?1", .{action});
                    if (fulfillments[index] == null) fulfillments[index] = finals[index];
                    try store_testing.exec(&storage, "UPDATE action_operation SET resolved_at=?1 WHERE action_id=?2", .{ at, action });
                    const work = (try store_testing.observeCommandForTesting(&storage, "resolution-message")).kind.message.?.work.?;
                    try std.testing.expectEqual(at, work.state.since());
                    try std.testing.expectEqual(if (index == 0) protocol.MessageProgressStatus.waiting_for_permission else .runnable, work.state.progress().?);
                    var request: protocol.ActivityPage = .{};
                    try request.session.set(session.slice());
                    const page = try store_core.activityPageForTesting(&storage, request);
                    try std.testing.expectEqual(at, page.work.work.state.since());
                    const bytes = try shared_fixtures.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current);
                    defer std.testing.allocator.free(bytes);
                    var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                    defer report.deinit();
                    const resolved = report.value.object.get("actions").?.object.get("resolved").?.array.items;
                    try std.testing.expectEqual(index + 1, resolved.len);
                    const publication: ?u64 = if (fulfillments[0] != null and fulfillments[1] != null) @max(fulfillments[0].?, fulfillments[1].?) else null;
                    for (resolved, 0..) |row, ordinal| {
                        try std.testing.expectEqual(actions[ordinal], try std.fmt.parseInt(u64, row.object.get("action").?.string, 10));
                        try std.testing.expectEqualStrings("denied", row.object.get("code").?.string);
                        try std.testing.expectEqual(finals[ordinal].?, try std.fmt.parseInt(u64, row.object.get("acceptance_position").?.string, 10));
                        const saved = row.object.get("presentation").?.object.get("publication_position").?;
                        const expected = if (promoted != null and promoted.? == ordinal) null else publication;
                        if (expected) |position| {
                            try std.testing.expectEqual(position, try std.fmt.parseInt(u64, saved.string, 10));
                        } else try std.testing.expect(saved == .null);
                    }
                }
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "Current, activity pages and Message progress report one work through an approval" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "mixed-config");
            try submitTestMessage(&storage, &tmp, "mixed-file", "mixed-message", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try submitTestMessage(&storage, &tmp, "mixed-queued-file", "mixed-queued", session.slice(), "wait behind approval");
            try settleTwoActionsForTesting(&storage, &tmp, binding, "mixed-metadata");
            const before = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
            defer std.testing.allocator.free(before);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, before, .{});
            defer parsed.deinit();
            const unresolved = parsed.value.object.get("actions").?.object.get("unresolved").?.array.items;
            try std.testing.expectEqual(2, unresolved.len);
            const first = unresolved[0];
            const actionable = parsed.value.object.get("actionable_permissions").?.array.items;
            try std.testing.expectEqual(1, actionable.len);
            try std.testing.expectEqualStrings(first.object.get("action").?.string, actionable[0].object.get("action").?.string);
            const action_id = try std.fmt.parseInt(u64, first.object.get("action").?.string, 10);
            try std.testing.expectEqualStrings("approval", parsed.value.object.get("work").?.object.get("state").?.object.get("kind").?.string);
            try pageWorkAgrees(&storage, parsed.value, action_id);
            var rounds = storage.testing_content_work.rounds;
            try std.testing.expectEqual(protocol.MessageProgressStatus.waiting_for_permission, (try store_testing.observeCommandForTesting(&storage, "mixed-message")).kind.message.?.work.?.state.progress().?);
            try std.testing.expectEqual(rounds + 1, storage.testing_content_work.rounds);
            rounds = storage.testing_content_work.rounds;
            const queued = try store_testing.observeCommandForTesting(&storage, "mixed-queued");
            try std.testing.expectEqual(rounds + 1, storage.testing_content_work.rounds);
            try std.testing.expect(queued.kind.message.?.queue.?.state == .queued);
            try std.testing.expectEqual(protocol.MessageRequestState.waiting_for_permission, queued.requestState().?);
            try std.testing.expectEqual(action_id, queued.kind.message.?.work.?.first_action.?);
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = action_id, .decision = .allow_once };
            try allow.key.set("mixed-allow");
            try allow.session.set(session.slice());
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);

            const after = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
            defer std.testing.allocator.free(after);
            var mixed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, after, .{});
            defer mixed.deinit();
            try std.testing.expectEqualStrings("pending", mixed.value.object.get("work").?.object.get("state").?.object.get("kind").?.string);
            try std.testing.expectEqual(@as(usize, 0), mixed.value.object.get("actionable_permissions").?.array.items.len);
            var message = (try store_testing.observeCommandForTesting(&storage, "mixed-message")).kind.message.?;
            try std.testing.expectEqualStrings("processing", @tagName(message.queue.?.state));
            try std.testing.expectEqual(protocol.MessageProgressStatus.runnable, message.work.?.state.progress().?);
            try std.testing.expectEqual(null, message.work.?.first_action);
            try pageWorkAgrees(&storage, mixed.value, null);

            const admission = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?;
            try std.testing.expect(admission.ordered);
            try std.testing.expectEqual(null, (try store_core.activityPageForTesting(&storage, .{ .session = session })).work.work.first_action);
            try storage.acknowledgeAction(admission.permit.binding, .{});
            const running = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
            defer std.testing.allocator.free(running);
            var bash = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, running, .{});
            defer bash.deinit();
            const state = bash.value.object.get("work").?.object.get("state").?.object;
            try std.testing.expectEqualStrings("tool", state.get("kind").?.string);
            try std.testing.expectEqualStrings("bash", bash.value.object.get("actions").?.object.get("unresolved").?.array.items[0].object.get("tool").?.string);
            try std.testing.expectEqualStrings("1", state.get("running").?.string);
            try std.testing.expectEqualStrings("1", state.get("approvals").?.string);
            rounds = storage.testing_content_work.rounds;
            message = (try store_testing.observeCommandForTesting(&storage, "mixed-message")).kind.message.?;
            try std.testing.expectEqual(rounds + 1, storage.testing_content_work.rounds);
            try std.testing.expectEqual(protocol.MessageProgressStatus.in_flight, message.work.?.state.progress().?);
            try pageWorkAgrees(&storage, bash.value, action_id + 1);
        }
    }.run);
}

fn pageWorkAgrees(store: *Store, report: std.json.Value, first_action: ?u64) !void {
    var request: protocol.ActivityPage = .{};
    try request.session.set(report.object.get("session").?.object.get("reference").?.string);
    const page = try store_core.activityPageForTesting(store, request);
    const work = report.object.get("work").?.object;
    var state: [protocol.WorkStateJson.max_json_bytes]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&state);
    try std.json.Stringify.value(work.get("state").?, .{}, &writer);
    var page_state: [protocol.WorkStateJson.max_json_bytes]u8 = undefined;
    var page_writer: std.Io.Writer = .fixed(&page_state);
    try (protocol.WorkStateJson{ .state = page.work.work.state }).writeJson(&page_writer);
    try std.testing.expectEqualStrings(writer.buffered(), page_writer.buffered());
    try std.testing.expectEqual(try std.fmt.parseInt(u64, work.get("turn").?.string, 10), page.work.work.turn.?);
    try std.testing.expectEqual(try std.fmt.parseInt(u64, work.get("operation").?.string, 10), page.work.work.operation.?);
    try std.testing.expectEqual(first_action, page.work.work.first_action);
    const session = report.object.get("session").?.object;
    try std.testing.expectEqual(try std.fmt.parseInt(u64, session.get("revision").?.string, 10), page.work.revision);
    try std.testing.expectEqualStrings(session.get("workspace").?.string, page.work.workspace.slice());
}

fn expectProgress(storage: *Store, key: []const u8, status: protocol.MessageProgressStatus) !void {
    const message = (try store_testing.observeCommandForTesting(storage, key)).kind.message.?;
    try std.testing.expectEqual(status, message.work.?.state.progress().?);
}

test "Current, activity pages and Message progress report one work in each state" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const session = try configureTestSession(&storage, "one-work-config");
            try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT created_at FROM session", .{}), try expectOneWork(&storage, &tmp, session.slice(), "idle"));

            try submitTestMessage(&storage, &tmp, "one-work-file", "one-work-message", session.slice(), "first");
            _ = try expectOneWork(&storage, &tmp, session.slice(), "pending");
            try expectProgress(&storage, "one-work-message", .runnable);
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT attempt_at FROM model_call", .{}), try expectOneWork(&storage, &tmp, session.slice(), "working"));
            try expectProgress(&storage, "one-work-message", .in_flight);

            try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
            try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT retry_scheduled_at FROM model_call", .{}), try expectOneWork(&storage, &tmp, session.slice(), "retrying"));
            try expectProgress(&storage, "one-work-message", .in_flight);
            try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE resolution_code IS NULL", .{});
            _ = try expectOneWork(&storage, &tmp, session.slice(), "pending");
            try expectProgress(&storage, "one-work-message", .runnable);

            const retry = (try admitRetryForTesting(&storage)).?.permit.binding;
            var diagnostic: [512]u8 = undefined;
            const quota: @import("../../transport_policy.zig").Quota = .{ .refusal = .quota, .resets_at = 1792940000 };
            try storage.settleModelAttemptFailure(retry, .{ .rejected = .{ .code = quota.failureCode(), .diagnostic = quota.format(&diagnostic), .request_id = .{}, .report = .empty } }, .ordinary, .{});
            try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT outcome_at FROM turn", .{}), try expectOneWork(&storage, &tmp, session.slice(), "failed"));
            {
                var request: protocol.ActivityPage = .{};
                try request.session.set(session.slice());
                const failed = (try store_core.activityPageForTesting(&storage, request)).work.work.state.failed;
                try std.testing.expectEqualStrings("provider_quota", failed.code.slice());
                try std.testing.expectEqual(@as(?u64, 1792940000), failed.resets_at);
            }

            const done = try configureTestSession(&storage, "one-work-done");
            const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
            try answerTestTurn(&storage, &tmp, done.slice(), "one-work-answer", &answer);
            _ = try expectOneWork(&storage, &tmp, done.slice(), "finished");

            const bash = try configureTestSessionAsk(&storage, "one-work-bash");
            try submitTestMessage(&storage, &tmp, "one-work-bash-file", "one-work-bash-message", bash.slice(), "propose");
            const proposing = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, proposing, "one-work-bash-metadata");
            _ = try expectOneWork(&storage, &tmp, bash.slice(), "approval");
            try expectProgress(&storage, "one-work-bash-message", .waiting_for_permission);
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation", .{}), .decision = .allow_once };
            try allow.key.set("one-work-allow");
            try allow.session.set(bash.slice());
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            const action = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
            _ = try expectOneWork(&storage, &tmp, bash.slice(), "tool");
            try expectProgress(&storage, "one-work-bash-message", .in_flight);
            var stop = try completeSessionStop("one-work-stop", bash.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT stopped_at FROM command WHERE session_ref IS NOT NULL", .{}), try expectOneWork(&storage, &tmp, bash.slice(), "stopping"));
            try expectProgress(&storage, "one-work-bash-message", .in_flight);
            _ = try storage.settleActionAttempt(action, .succeeded, "Bash succeeded.", .{});
            _ = try expectOneWork(&storage, &tmp, bash.slice(), "stopped");
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "Full reports every closed Action resolution without fencing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const session = try configureTestSessionAsk(&storage, "shutdown-report-config");
            try submitTestMessage(&storage, &tmp, "shutdown-report-message", "shutdown-report-message", session.slice(), "execute");
            const model_binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{.{
                .item_id = "shutdown-report-item",
                .name = "bash",
                .encoded_call_id = "shutdown-report-call",
                .decoded_call_id = "shutdown-report-call",
                .encoded_arguments = "{\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":1234}",
                .decoded_arguments = "{\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":1234}",
            }};
            try settleCallsForTesting(&storage, &tmp, model_binding, "shutdown-report-metadata", &calls);
            const action_id = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation", .{});
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = action_id, .decision = .allow_once };
            try allow.key.set("shutdown-report-allow");
            try allow.session.set(session.slice());
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            var input: ActionExecutionInput = undefined;
            const action_binding = (try storage.admitNextBash(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{}, &input)).?.permit.binding;
            try std.testing.expectEqual(@as(u64, 1234), input.timeout_ms);
            try std.testing.expectEqual(
                ActionSettlement.Outcome.effect,
                (try storage.settleActionAttempt(action_binding, .infrastructure_shutdown, "Host shutdown.", .{})).outcome,
            );

            const report_bytes = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(report_bytes);
            var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, report_bytes, .{});
            defer report.deinit();
            const actions = report.value.object.get("full").?.object.get("actions").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), actions.len);
            try std.testing.expectEqualStrings("infrastructure_shutdown", actions[0].object.get("resolution").?.string);
            try std.testing.expectEqualStrings("Host shutdown.", actions[0].object.get("result").?.object.get("text").?.string);
            try std.testing.expect(!storage.isFenced());
            _ = try storage.inspectSessionForTesting(session.slice());
        }
    }.run);
}

test "report scratch exhaustion is an observation failure without Store fencing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "report-config");
            var root: [protocol.max_store_bytes]u8 = undefined;
            const root_length = try tmp.dir.realPath(std.testing.io, &root);
            var used = std.atomic.Value(u64).init(0);
            try std.testing.expectError(error.ReportScratchExhausted, testingCaptureSessionReport(&storage, session.slice(), .{
                .scratch_path = root[0..root_length],
                .scratch_budget = .{ .used = &used, .limit = 1 },
                .request_number = 1,
                .execution = .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 },
            }));
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
            try std.testing.expect(!storage.isFenced());
            try std.testing.expect((try storage.inspectSessionForTesting(session.slice())).found);
        }
    }.run);
}

test "report unlink failure retains a startup-owned zero-request file" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "report-unlink-config");
            var root: [protocol.max_store_bytes]u8 = undefined;
            const root_length = try tmp.dir.realPath(std.testing.io, &root);
            var used = std.atomic.Value(u64).init(0);
            try std.testing.expectError(error.ReportScratchCleanupFailed, testingCaptureSessionReport(&storage, session.slice(), .{
                .scratch_path = root[0..root_length],
                .scratch_budget = .{ .used = &used, .limit = 1024 * 1024 },
                .request_number = 0,
                .execution = .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 },
                .fail_unlink = true,
            }));
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
            try std.testing.expectEqual(std.Io.File.Kind.file, (try tmp.dir.statFile(std.testing.io, "report-0-1.tmp", .{})).kind);
            try tmp.dir.deleteFile(std.testing.io, "report-0-1.tmp");
        }
    }.run);
}

fn reportRoundsForTesting(case: *store_testing.Case, shape: TestingWorkShape) !u32 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try shape.make(&storage, &tmp, "report-rounds");
    var root: [protocol.max_store_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &root);
    var used = std.atomic.Value(u64).init(0);
    var capture: report_domain.SessionReportCapture = .{ .io = std.testing.io, .writer = null, .budget = .{ .used = &used, .limit = 1024 * 1024 } };
    try capture.create(root[0..length], 1, false);
    defer capture.deinit();
    const entry = try store_core.enterFixture(storage.testingLane(), .none);
    defer entry.release();
    var a: reads_domain.EdgeReadAccess = .open(&entry);
    defer a.deinit();
    var reply: TestingReportReply = .{ .capture = &capture, .execution = .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 } };
    var watched: session_report_read_domain.Watched(*TestingReportReply) = .{ .visitor = &reply };
    const before = storage.testing_content_work.rounds;
    try std.testing.expect(try session_report_read_domain.readHead(&a, session.slice(), .current, &watched));
    return storage.testing_content_work.rounds - before;
}

test "a Current report takes its reads' dependency depth in rounds, not its rows" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try std.testing.expectEqual(@as(u32, 6), try reportRoundsForTesting(case, .idle));
            try std.testing.expectEqual(@as(u32, 6), try reportRoundsForTesting(case, .finished));
            try std.testing.expectEqual(@as(u32, 8), try reportRoundsForTesting(case, .stopped));
            try std.testing.expectEqual(@as(u32, 4), try reportRoundsForTesting(case, .awaiting));
        }
    }.run);
}

test "Current report work is independent of terminal tool history, in rounds" {
    try store_testing.forEachEngine(struct {
        const calls = [_]TestingCall{.{ .item_id = "current-cost-item", .name = "unknown", .encoded_call_id = "current-cost-call", .decoded_call_id = "current-cost-call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};

        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "current-cost-config");
            try appendCompletedGroups(&storage, &tmp, session.slice(), 0, 16);
            const baseline = baseline: {
                var fork_tmp = std.testing.tmpDir(.{});
                defer fork_tmp.cleanup();
                var fork: Store = undefined;
                try store_testing.StoreFork.openCurrent(engine, &storage, &tmp, &fork, &fork_tmp);
                defer fork.close() catch unreachable;
                break :baseline try measure(&fork, &fork_tmp, session.slice());
            };
            try appendCompletedGroups(&storage, &tmp, session.slice(), 16, 64);
            try std.testing.expectEqual(baseline, try measure(&storage, &tmp, session.slice()));
        }

        fn appendCompletedGroups(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, first: usize, last: usize) !void {
            for (first..last) |index| {
                var file_buffer: [64]u8 = undefined;
                var key_buffer: [64]u8 = undefined;
                var metadata_buffer: [64]u8 = undefined;
                try submitTestMessage(storage, tmp, try std.fmt.bufPrint(&file_buffer, "current-cost-file-{d}", .{index}), try std.fmt.bufPrint(&key_buffer, "current-cost-message-{d}", .{index}), session, "call");
                const source = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCallsForTesting(storage, tmp, source, try std.fmt.bufPrint(&metadata_buffer, "current-cost-metadata-{d}", .{index}), &calls);
                const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try storage.settleModelAttemptFailure(continuation, .{ .uncorrelated = "provider_http_422" }, .ordinary, .{});
            }
        }

        fn measure(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8) !u16 {
            try submitTestMessage(storage, tmp, "current-cost-active-file", "current-cost-active-message", session, "active");
            const active = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTestingWithFaults(storage, tmp, active, "current-cost-active-metadata", &calls, .{}, "{\"input_tokens\":10,\"output_tokens\":0}");
            var root: [protocol.max_store_bytes]u8 = undefined;
            const root_length = try tmp.dir.realPath(std.testing.io, &root);
            var used = std.atomic.Value(u64).init(0);
            const counter = TwinRounds.start(storage);
            var report = try testingCaptureSessionReport(storage, session, .{
                .scratch_path = root[0..root_length],
                .scratch_budget = .{ .used = &used, .limit = 1024 * 1024 },
                .request_number = 1,
                .execution = .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 },
            });
            const taken = counter.taken();
            report.deinit();
            return taken;
        }
    }.run);
}

test "a Current report's work grows linearly in one Operation's calls, as main's did, in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var rounds: [3]u16 = undefined;
            inline for (.{ 16, 64, 256 }, &rounds) |calls, *cost| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try rejectedCallsForTesting(&storage, &tmp, calls);
                const counter = TwinRounds.start(&storage);
                std.testing.allocator.free(try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 64 * 1024 * 1024, .current));
                cost.* = counter.taken();
            }
            std.testing.expect(rounds[0] == rounds[1] and rounds[1] == rounds[2]) catch |err| {
                std.debug.print("rounds: {any}\n", .{rounds});
                return err;
            };
        }
    }.run);
}

test "served work intents imply admission across permission and control states" {
    try store_testing.forEachEngine(struct {
        const Scenario = enum { idle, queued, in_flight, retrying, finished, owed, stopped, stopping, stopping_queued, stopping_owed, approval, message_decline, mixed };
        const Intent = enum { stop, interrupt, decide };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Scenario)) |scenario| for (std.enums.values(Intent)) |intent| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSessionAsk(&storage, "intent-domain-config");
                var old_action: u64 = 0;
                if (scenario != .idle) {
                    try submitTestMessage(&storage, &tmp, "intent-input", "intent-first", session.slice(), "run");
                    if (scenario != .queued) {
                        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                        if (scenario == .retrying) {
                            try storage.settleModelAttemptFailure(model, .{ .uncorrelated = "provider_temporary_http_429" }, .{ .retryable = .{ .waits_ms = .{ 60_000, 60_000, 60_000 } } }, .{});
                        } else if (scenario == .finished or scenario == .owed) {
                            try store_testing.settleItemsForTesting(&storage, &tmp, model, &.{"{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done.\"}]}"}, "Done.");
                            if (scenario == .owed) {
                                const child = try configureTestSession(&storage, "intent-owed-child");
                                try store_testing.attach(&storage, session.slice(), child.slice());
                                try submitTestMessage(&storage, &tmp, "intent-owed-file", "intent-owed-message", child.slice(), "child work");
                                try store_testing.drainPeerMail(&storage);
                            }
                        } else if (scenario == .stopped) {
                            var stop = try completeSessionStop("intent-prior-stop", session.slice());
                            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                        } else if (scenario != .in_flight) {
                            try settleTwoActionsForTesting(&storage, &tmp, model, "intent-calls");
                            old_action = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation WHERE session_ref=?1", .{session.slice()});
                            if (scenario == .stopping or scenario == .stopping_queued or scenario == .stopping_owed) {
                                var allow: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = old_action, .decision = .allow_once };
                                try allow.key.set("intent-allow-running");
                                try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
                                _ = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?;
                                var stop = try completeSessionStop("intent-running-stop", session.slice());
                                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                                if (scenario == .stopping_queued) try submitTestMessage(&storage, &tmp, "intent-after-stop-file", "intent-after-stop", session.slice(), "new work");
                                if (scenario == .stopping_owed) {
                                    const child = try configureTestSession(&storage, "intent-stopping-child");
                                    try store_testing.attach(&storage, session.slice(), child.slice());
                                    try submitTestMessage(&storage, &tmp, "intent-stopping-child-file", "intent-stopping-child-message", child.slice(), "child work");
                                    try store_testing.drainPeerMail(&storage);
                                }
                            }
                            if (scenario == .mixed) {
                                const other = old_action;
                                old_action = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation WHERE session_ref=?1", .{session.slice()});
                                var promote: @import("../../command_input.zig").ActionBackgroundCommand = .{ .session = session, .action_id = old_action };
                                try promote.key.set("intent-promote");
                                try std.testing.expect(storage.backgroundAction(.{ .command = &promote }, .{}) == .accepted);
                                var deny: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = other, .decision = .deny };
                                try deny.key.set("intent-deny-sibling");
                                try std.testing.expect(storage.decidePermission(&deny, .{}) == .accepted);
                            }
                            if (scenario == .message_decline or scenario == .mixed) {
                                try submitTestMessage(&storage, &tmp, "intent-next-file", "intent-next", session.slice(), "new instructions");
                            }
                            if (scenario == .mixed) {
                                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                                try settleTwoActionsForTesting(&storage, &tmp, next, "intent-next-calls");
                            }
                        }
                    }
                }
                if (scenario == .message_decline or scenario == .mixed) {
                    var late: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = old_action, .decision = .allow_once };
                    try late.key.set("intent-late-allow");
                    const rejected = storage.decidePermission(&late, .{});
                    try std.testing.expect(rejected == .rejected and rejected.rejected.code == .action_not_pending);
                }
                var request: protocol.ActivityPage = .{};
                request.session = session;
                const work = (try store_core.activityPageForTesting(&storage, request)).work.work;
                try std.testing.expectEqual(scenario != .idle and scenario != .finished and scenario != .stopped and scenario != .stopping, work.actions.stop);
                try std.testing.expectEqual(scenario == .in_flight, work.actions.interrupt != null);
                try std.testing.expectEqual(scenario == .approval or scenario == .mixed, work.actions.decide != null);
                try std.testing.expectEqual(work.actions.decide, work.first_action);
                if (scenario == .mixed) try std.testing.expect(work.actions.decide.? > old_action);
                if (scenario == .message_decline) {
                    const observed = try store_testing.observeCommandForTesting(&storage, "intent-first");
                    try std.testing.expectEqual(protocol.MessageRequestState.waiting_for_permission, observed.requestState().?);
                    try std.testing.expectEqual(@as(?u64, null), observed.kind.message.?.work.?.first_action);
                }
                if (scenario == .message_decline or scenario == .mixed) {
                    const bytes = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current);
                    defer std.testing.allocator.free(bytes);
                    var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                    defer report.deinit();
                    const permissions = report.value.object.get("actionable_permissions").?.array.items;
                    try std.testing.expectEqual(@as(usize, if (scenario == .mixed) 1 else 0), permissions.len);
                    for (permissions) |permission| try std.testing.expectEqual(work.first_action.?, try std.fmt.parseInt(u64, permission.object.get("action").?.string, 10));
                    const observed = try store_testing.observeCommandForTesting(&storage, "intent-next");
                    try std.testing.expectEqual(protocol.MessageRequestState.waiting_for_permission, observed.requestState().?);
                    try std.testing.expectEqualDeep(work, observed.kind.message.?.work.?);
                    if (scenario == .message_decline) {
                        const original = try store_testing.observeCommandForTesting(&storage, "intent-first");
                        try std.testing.expectEqual(protocol.MessageRequestState.waiting_for_permission, original.requestState().?);
                        try std.testing.expectEqualDeep(work, original.kind.message.?.work.?);
                    }
                }
                switch (intent) {
                    .stop => if (work.actions.stop) {
                        var stop = try completeSessionStop("intent-stop", session.slice());
                        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    },
                    .interrupt => if (work.actions.interrupt) |target| {
                        var interrupt: protocol.ModelInterruptionCommand = .{ .session = session, .turn_id = target.turn, .operation_id = target.operation };
                        try interrupt.key.set("intent-interrupt");
                        try std.testing.expect(storage.interruptModel(&interrupt, .{}) == .accepted);
                    },
                    .decide => if (work.actions.decide) |action| {
                        var decision: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = action, .decision = .allow_once };
                        try decision.key.set("intent-decide");
                        try std.testing.expect(storage.decidePermission(&decision, .{}) == .accepted);
                    },
                }
            };
        }
    }.run);
}

test "compound report preparation can cancel and restarts stale pressure before visitor output" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "report-pressure-config");
            try submitTestMessage(&storage, &tmp, "report-pressure-first", "report-pressure-first", session.slice(), "first");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const parts: [65]store_testing.MessagePart = @splat(.{ .bytes = "report pressure text" });
            try store_testing.submitTestMessageParts(&storage, &tmp, "report-pressure-parts", session.slice(), &parts);
            try settleCallsForTestingWithFaults(&storage, &tmp, first, "report-pressure-answer", &.{}, .{}, "{\"input_tokens\":990,\"output_tokens\":0}");

            var root: [protocol.max_store_bytes]u8 = undefined;
            const root_length = try tmp.dir.realPath(std.testing.io, &root);
            var used = std.atomic.Value(u64).init(0);
            var capture: report_domain.SessionReportCapture = .{ .io = std.testing.io, .writer = null, .budget = .{ .used = &used, .limit = 1024 * 1024 } };
            try capture.create(root[0..root_length], 73, false);
            defer capture.deinit();
            var reply: TestingReportReply = .{ .capture = &capture, .execution = .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 } };
            var pressure: session_report_read_domain.Pressure = .{};
            var token: ?@import("../../change_ring.zig").SessionToken = null;
            try std.testing.expect(!try storage.readSessionReportStep(session.slice(), .full, &reply, &pressure, &token));
            try std.testing.expectEqual(@as(u64, 0), capture.length);
            try std.testing.expectEqual(@as(usize, 0), capture.buffered);
            const Read = @import("../domain/model_admission.zig").PartsPressure.Read;
            const mapped = try @import("../../os/pages.zig").Mapped(Read).map();
            defer mapped.unmap();
            const read = mapped.value;
            try pressure.prepare(read);
            defer read.deinit();
            var steps: usize = 0;
            while (read.cursor == null) : (steps += 1) {
                try std.testing.expect(steps < 16);
                try std.testing.expect(!try storage.advancePartsPressure(read));
            }
            read.deinit();
            try std.testing.expect(read.cursor == null);
            try std.testing.expect(!storage.isFenced());
            try pressure.resolve(&storage, read);
            try submitTestMessage(&storage, &tmp, "report-pressure-later", "report-pressure-later", session.slice(), "later");
            try std.testing.expect(!try storage.readSessionReportStep(session.slice(), .full, &reply, &pressure, &token));
            try std.testing.expect(!pressure.hasRead());
            try std.testing.expectEqual(@as(u64, 0), capture.length);
            try std.testing.expectEqual(@as(usize, 0), capture.buffered);
            try pressure.resolve(&storage, read);
            try std.testing.expect(try storage.readSessionReportStep(session.slice(), .full, &reply, &pressure, &token));
            var report = try capture.seal();
            defer report.deinit();
            const body = try std.testing.allocator.alloc(u8, @intCast(report.length));
            defer std.testing.allocator.free(body);
            try std.testing.expectEqual(body.len, try report.read(0, body));
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
            defer parsed.deinit();
            const fresh_body = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(fresh_body);
            try std.testing.expectEqualStrings(fresh_body, body);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "Current reports preserve equal distinct and empty loaded tool names" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Variant = struct { tools: []const []const u8, loaded: ?[]const []const u8 };
            const variants = [_]Variant{
                .{ .tools = &.{ "bash", "find_tools" }, .loaded = null },
                .{ .tools = &.{ "bash", "find_tools" }, .loaded = &.{ "bash", "find_tools" } },
                .{ .tools = &.{ "bash", "find_tools" }, .loaded = &.{"find_tools"} },
                .{ .tools = &.{}, .loaded = &.{} },
            };
            for (variants) |variant| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var workspace: [protocol.max_workspace_bytes]u8 = undefined;
                var command = try store_testing.completeConfiguration("report-names-config", "", try store_testing.canonicalCwd(std.testing.io, &workspace), "model-a");
                command.configuration.tools = try .of(variant.tools);
                if (variant.loaded) |loaded| command.configuration.loaded_tools = try .of(loaded);
                const configured = try storage.configure(&command, .{});
                try std.testing.expect(configured == .accepted);
                const body = try testingSessionReport(&storage, &tmp, configured.accepted.session.slice(), 1024 * 1024);
                defer std.testing.allocator.free(body);
                var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
                defer parsed.deinit();
                const session = parsed.value.object.get("session").?.object;
                const tools = session.get("tools").?.array.items;
                const loaded = session.get("loaded_tools").?.array.items;
                const expected = variant.loaded orelse variant.tools;
                try std.testing.expectEqual(variant.tools.len, tools.len);
                try std.testing.expectEqual(expected.len, loaded.len);
                for (tools, variant.tools) |actual, name| try std.testing.expectEqualStrings(name, actual.string);
                for (loaded, expected) |actual, name| try std.testing.expectEqualStrings(name, actual.string);
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

fn expectReportedAppTools(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, expected: []const []const u8) !void {
    const body = try testingSessionReport(storage, tmp, session, 1024 * 1024);
    defer std.testing.allocator.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const declared = parsed.value.object.get("session").?.object.get("app_tools");
    const items = if (declared) |value| value.array.items else &.{};
    try std.testing.expectEqual(expected.len, items.len);
    for (items, expected) |actual, name| try std.testing.expectEqualStrings(name, actual.string);
}

fn declareReportAppTools(configuration: *wire_request.Configuration, bytes: []const u8) void {
    configuration.app_tools = .{ .state = .value, .borrowed = bytes.ptr, .length = bytes.len, .digest = protocol.contentDigest(bytes) };
}

test "SH-146 Current reports name the lane root's app tools on the root, a child and a grandchild" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace_path = try store_testing.canonicalCwd(std.testing.io, &workspace);
            const first = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}},{\"name\":\"look\",\"description\":\"Look.\",\"input_schema\":{\"type\":\"object\"}}]";
            const second = "[{\"name\":\"other\",\"description\":\"Other.\",\"input_schema\":{\"type\":\"object\"}}]";

            var root_command = try store_testing.completeConfiguration("app-report-root", "", workspace_path, "model-a");
            declareReportAppTools(&root_command.configuration, first);
            const root_reply = try storage.configure(&root_command, .{});
            try std.testing.expect(root_reply == .accepted);
            const root = root_reply.accepted.session.slice();

            var child: wire_request.ConfigureCommand = .{};
            try child.key.set("app-report-child");
            child.configuration = try shared_fixtures.testingAgentSpec(&.{}, "bypass");
            child.configuration.parent.state = .value;
            try child.configuration.parent.value.set(root);
            const child_reply = try storage.configure(&child, .{});
            try std.testing.expect(child_reply == .accepted);
            const child_ref = child_reply.accepted.session.slice();

            var grandchild: wire_request.ConfigureCommand = .{};
            try grandchild.key.set("app-report-grandchild");
            grandchild.configuration = try shared_fixtures.testingAgentSpec(&.{}, "bypass");
            grandchild.configuration.parent.state = .value;
            try grandchild.configuration.parent.value.set(child_ref);
            const grandchild_reply = try storage.configure(&grandchild, .{});
            try std.testing.expect(grandchild_reply == .accepted);
            const grandchild_ref = grandchild_reply.accepted.session.slice();

            try expectReportedAppTools(&storage, &tmp, root, &.{ "ask", "look" });
            try expectReportedAppTools(&storage, &tmp, child_ref, &.{ "ask", "look" });
            try expectReportedAppTools(&storage, &tmp, grandchild_ref, &.{ "ask", "look" });

            var replace: wire_request.ConfigureCommand = .{};
            try replace.key.set("app-report-replace");
            try replace.session.set(root);
            declareReportAppTools(&replace.configuration, second);
            try std.testing.expect((try storage.configure(&replace, .{})) == .accepted);
            try expectReportedAppTools(&storage, &tmp, root, &.{"other"});
            try expectReportedAppTools(&storage, &tmp, child_ref, &.{"other"});
            try expectReportedAppTools(&storage, &tmp, grandchild_ref, &.{"other"});

            var clear: wire_request.ConfigureCommand = .{};
            try clear.key.set("app-report-clear");
            try clear.session.set(root);
            declareReportAppTools(&clear.configuration, "[]");
            try std.testing.expect((try storage.configure(&clear, .{})) == .accepted);
            try expectReportedAppTools(&storage, &tmp, root, &.{});
            try expectReportedAppTools(&storage, &tmp, child_ref, &.{});
            try expectReportedAppTools(&storage, &tmp, grandchild_ref, &.{});
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

fn expectFullRevisionAppTools(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, expected: []const []const []const u8) !void {
    const body = try testingSessionReportWithProfile(storage, tmp, session, 1024 * 1024, .full);
    defer std.testing.allocator.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const revisions = parsed.value.object.get("full").?.object.get("session_revisions").?.array.items;
    try std.testing.expectEqual(expected.len, revisions.len);
    for (revisions, expected, 1..) |row, names, revision| {
        var buffer: [20]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buffer, "{d}", .{revision}), row.object.get("revision").?.string);
        const declared = row.object.get("app_tools").?.array.items;
        try std.testing.expectEqual(names.len, declared.len);
        for (declared, names) |actual, name| try std.testing.expectEqualStrings(name, actual.string);
    }
}

test "SH-147 Full reports name each revision's app tools across a declaration, a re-declaration and a clear" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace_path = try store_testing.canonicalCwd(std.testing.io, &workspace);
            const first = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}},{\"name\":\"look\",\"description\":\"Look.\",\"input_schema\":{\"type\":\"object\"}}]";
            const second = "[{\"name\":\"other\",\"description\":\"Other.\",\"input_schema\":{\"type\":\"object\"}}]";

            var root_command = try store_testing.completeConfiguration("app-full-root", "", workspace_path, "model-a");
            declareReportAppTools(&root_command.configuration, first);
            const root_reply = try storage.configure(&root_command, .{});
            try std.testing.expect(root_reply == .accepted);
            const root = root_reply.accepted.session.slice();
            try expectFullRevisionAppTools(&storage, &tmp, root, &.{&.{ "ask", "look" }});

            var child: wire_request.ConfigureCommand = .{};
            try child.key.set("app-full-child");
            child.configuration = try shared_fixtures.testingAgentSpec(&.{}, "bypass");
            child.configuration.parent.state = .value;
            try child.configuration.parent.value.set(root);
            const child_reply = try storage.configure(&child, .{});
            try std.testing.expect(child_reply == .accepted);
            const child_ref = child_reply.accepted.session.slice();
            try expectFullRevisionAppTools(&storage, &tmp, child_ref, &.{&.{}});
            try expectReportedAppTools(&storage, &tmp, child_ref, &.{ "ask", "look" });

            var replace: wire_request.ConfigureCommand = .{};
            try replace.key.set("app-full-replace");
            try replace.session.set(root);
            declareReportAppTools(&replace.configuration, second);
            try std.testing.expect((try storage.configure(&replace, .{})) == .accepted);
            try expectFullRevisionAppTools(&storage, &tmp, root, &.{ &.{ "ask", "look" }, &.{"other"} });
            try expectReportedAppTools(&storage, &tmp, root, &.{"other"});

            var clear: wire_request.ConfigureCommand = .{};
            try clear.key.set("app-full-clear");
            try clear.session.set(root);
            declareReportAppTools(&clear.configuration, "[]");
            try std.testing.expect((try storage.configure(&clear, .{})) == .accepted);
            try expectFullRevisionAppTools(&storage, &tmp, root, &.{ &.{ "ask", "look" }, &.{"other"}, &.{} });
            try expectReportedAppTools(&storage, &tmp, root, &.{});
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "Current lists each unresolved background Action with its start, value count and latest value until it resolves" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "background-list-config");
            try submitTestMessage(&storage, &tmp, "background-list-file", "background-list-message", session.slice(), "propose");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, model, "background-list-calls");
            var input: ActionExecutionInput = undefined;
            const running = (try storage.admitNextBash(.{ .free_credit = .one, .mcp_open = true }, 30_000, .{}, &input)).?.permit.binding;
            const waiting = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation WHERE parent_operation_id=?1", .{model.operation_id});
            try std.testing.expect(waiting != running.action_id);

            const Expected = struct { action: u64, attempted: bool, values: u64, latest: ?[]const u8, line: []const u8 = "" };
            const check = struct {
                fn report(s: *Store, dir: *std.testing.TmpDir, reference: []const u8, expected: []const Expected) !void {
                    const bytes = try shared_fixtures.testingSessionReportWithProfile(s, dir, reference, 1024 * 1024, .current);
                    defer std.testing.allocator.free(bytes);
                    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                    defer parsed.deinit();
                    const rows = parsed.value.object.get("background_actions").?.array.items;
                    try std.testing.expectEqual(expected.len, rows.len);
                    for (rows, expected) |row, want| {
                        const fields = row.object;
                        try std.testing.expectEqual(want.action, try std.fmt.parseInt(u64, fields.get("action").?.string, 10));
                        try std.testing.expectEqualStrings("bash", fields.get("tool").?.string);
                        try std.testing.expectEqual(want.attempted, fields.get("attempted_at").? != .null);
                        try std.testing.expect(try std.fmt.parseInt(u64, fields.get("background_at").?.string, 10) > 0);
                        try std.testing.expectEqual(want.values, try std.fmt.parseInt(u64, fields.get("values").?.string, 10));
                        const latest = fields.get("latest_value").?;
                        if (want.latest) |text| {
                            try std.testing.expectEqual(want.values, try std.fmt.parseInt(u64, latest.object.get("ordinal").?.string, 10));
                            try std.testing.expect(try std.fmt.parseInt(u64, latest.object.get("published_at").?.string, 10) > 0);
                            try std.testing.expectEqual(text.len, try std.fmt.parseInt(u64, latest.object.get("text").?.object.get("bytes").?.string, 10));
                            try std.testing.expectEqualStrings(want.line, latest.object.get("line").?.string);
                        } else try std.testing.expect(latest == .null);
                    }
                }
            };

            try check.report(&storage, &tmp, session.slice(), &.{});
            for ([_]u64{ running.action_id, waiting }, [_][]const u8{ "background-list-running", "background-list-waiting" }) |action, key| {
                var command: @import("../../command_input.zig").ActionBackgroundCommand = .{ .session = session, .action_id = action };
                try command.key.set(key);
                try std.testing.expect(storage.backgroundAction(.{ .command = &command }, .{}) == .accepted);
            }
            try check.report(&storage, &tmp, session.slice(), &.{
                .{ .action = running.action_id, .attempted = true, .values = 0, .latest = null },
                .{ .action = waiting, .attempted = false, .values = 0, .latest = null },
            });

            try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), "first", "one")) == .accepted);
            try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), "second", "\r\n  second value\nmore detail")) == .accepted);
            try check.report(&storage, &tmp, session.slice(), &.{
                .{ .action = running.action_id, .attempted = true, .values = 2, .latest = "\r\n  second value\nmore detail", .line = "second value" },
                .{ .action = waiting, .attempted = false, .values = 0, .latest = null },
            });

            const long_bytes: [2 * 700]u8 = @bitCast(@as([700][2]u8, @splat("é".*)));
            const long: []const u8 = &long_bytes;
            try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), "third", long)) == .accepted);
            const first_line = @import("../../first_line.zig");
            const shown = first_line.cut(first_line.max_line_bytes, long);
            const cut = shown.slice();
            try std.testing.expect(std.mem.endsWith(u8, cut, first_line.ellipsis) and std.unicode.utf8ValidateSlice(cut));
            try check.report(&storage, &tmp, session.slice(), &.{
                .{ .action = running.action_id, .attempted = true, .values = 3, .latest = long, .line = cut },
                .{ .action = waiting, .attempted = false, .values = 0, .latest = null },
            });

            _ = try storage.settleActionAttempt(running, .succeeded, "background final", .{});
            try check.report(&storage, &tmp, session.slice(), &.{
                .{ .action = waiting, .attempted = false, .values = 0, .latest = null },
            });

            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "Current lists a background Action while it awaits permission and after it is allowed" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const asking = try configureTestSessionAsk(&storage, "background-list-ask-config");
            try submitTestMessage(&storage, &tmp, "background-list-ask-file", "background-list-ask-message", asking.slice(), "propose");
            const asked = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, asked, "background-list-ask-calls");
            const awaiting = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation WHERE parent_operation_id=?1", .{asked.operation_id});
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT authorized FROM action_operation WHERE action_id=?1", .{awaiting}));
            try expectBackgroundActions(&storage, &tmp, asking.slice(), &.{});
            var promotion: @import("../../command_input.zig").ActionBackgroundCommand = .{ .session = asking, .action_id = awaiting };
            try promotion.key.set("background-list-ask-promote");
            try std.testing.expect(storage.backgroundAction(.{ .command = &promotion }, .{}) == .accepted);
            try expectBackgroundActions(&storage, &tmp, asking.slice(), &.{awaiting});
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = awaiting, .decision = .allow_once };
            try allow.key.set("background-list-ask-allow");
            try allow.session.set(asking.slice());
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            try expectBackgroundActions(&storage, &tmp, asking.slice(), &.{awaiting});
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a call field a database team deleted reads unavailable in both reports after its Turn ended, and a private one answers SessionDamaged without fencing" {
    try store_testing.forEachEngine(struct {
        const Target = enum { background_name, background_call_id, background_arguments, denied_call_id, denied_arguments };

        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |private| for (std.enums.values(Target)) |target| damaged(case, private, target) catch |err| {
                std.debug.print("private={} {s}\n", .{ private, @tagName(target) });
                return err;
            };
        }

        fn damaged(case: *store_testing.Case, private: bool, target: Target) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "ended-fields-config");
            try submitTestMessage(&storage, &tmp, "ended-fields-file", "ended-fields-message", session.slice(), "propose");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, model, "ended-fields-calls");
            const denied = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation WHERE parent_operation_id=?1", .{model.operation_id});
            const background = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation WHERE parent_operation_id=?1", .{model.operation_id});
            var promotion: @import("../../command_input.zig").ActionBackgroundCommand = .{ .session = session, .action_id = background };
            try promotion.key.set("ended-fields-promote");
            try std.testing.expect(storage.backgroundAction(.{ .command = &promotion }, .{}) == .accepted);
            try shared_fixtures.denyForTesting(&storage, session.slice(), "ended-fields-deny", denied);
            const continued = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
            const answer = [_][]const u8{"{\"type\":\"message\",\"id\":\"ended-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done.\"}]}"};
            try store_testing.settleItemsForTesting(&storage, &tmp, continued, &answer, "Done.");
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE outcome_code IS NULL", .{}));

            const action: u64, const field: u64, const column: []const u8 = switch (target) {
                .background_name => .{ background, 0, "tool" },
                .background_call_id => .{ background, 1, "call_id" },
                .background_arguments => .{ background, 2, "arguments" },
                .denied_call_id => .{ denied, 1, "call_id" },
                .denied_arguments => .{ denied, 2, "arguments" },
            };
            const content_id = try store_testing.queryU64(&storage, "SELECT CASE ?2 WHEN 0 THEN t.name_content_id WHEN 1 THEN t.call_id_content_id ELSE t.arguments_content_id END " ++
                "FROM model_output_item t JOIN action_operation a ON a.parent_operation_id=t.operation_id AND a.call_ordinal=t.call_ordinal WHERE a.action_id=?1", .{ action, field });
            const listed = action == background;
            if (private) {
                try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{content_id});
                if (listed) {
                    try std.testing.expectError(error.SessionDamaged, testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current));
                } else {
                    std.testing.allocator.free(try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current));
                    try std.testing.expect(!storage.isFenced());
                    try std.testing.expectError(error.SessionDamaged, testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full));
                }
                try std.testing.expect(!storage.isFenced());
                return;
            }
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
            const current = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current);
            defer std.testing.allocator.free(current);
            var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, current, .{});
            defer report.deinit();
            const unresolved = report.value.object.get("actions").?.object.get("unresolved").?.array.items;
            const running = report.value.object.get("background_actions").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), unresolved.len);
            try std.testing.expectEqual(@as(usize, 1), running.len);
            if (listed) try std.testing.expectEqualStrings("unavailable", unresolved[0].object.get(column).?.object.get("type").?.string);
            if (target == .background_name) {
                try std.testing.expectEqualStrings("unavailable", running[0].object.get("tool").?.object.get("type").?.string);
                try std.testing.expectEqualStrings("pending", unresolved[0].object.get("authorization").?.string);
                try std.testing.expect(unresolved[0].object.get("server") == null and running[0].object.get("server") == null);
            } else {
                try std.testing.expectEqualStrings("bash", unresolved[0].object.get("tool").?.string);
                try std.testing.expectEqualStrings("bash", running[0].object.get("tool").?.string);
            }
            const full = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(full);
            try std.testing.expect(std.mem.indexOf(u8, full, "{\"type\":\"unavailable\"}") != null);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

fn expectBackgroundActions(storage: *Store, dir: *std.testing.TmpDir, session: []const u8, expected: []const u64) !void {
    const bytes = try shared_fixtures.testingSessionReportWithProfile(storage, dir, session, 1024 * 1024, .current);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    const rows = parsed.value.object.get("background_actions").?.array.items;
    try std.testing.expectEqual(expected.len, rows.len);
    for (rows, expected) |row, action| {
        try std.testing.expectEqual(action, try std.fmt.parseInt(u64, row.object.get("action").?.string, 10));
        try std.testing.expect(row.object.get("attempted_at").? == .null);
        try std.testing.expectEqualStrings("bash", row.object.get("tool").?.string);
    }
}
