const activity_window = @import("../../activity_window.zig");
const ActivityRow = activity_window.Row;
const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const content_value = @import("../../content_value.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const content_domain = @import("../domain/content.zig");
const old_store = @import("../old_store.zig");
const historical_domain = @import("../domain/historical.zig");
const skills_domain = @import("../domain/skills.zig");
const store_testing = @import("../testing.zig");
const HistoricalEntryKind = historical_domain.HistoricalEntryKind;
const TestingReader = store_testing.TestingReader;
const TestingPage = store_testing.TestingPage;
const TestingAnswerPart = store_testing.TestingAnswerPart;
const answerTestTurn = store_testing.answerTestTurn;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCall = shared_fixtures.TestingCall;
const TwinRounds = shared_fixtures.TwinRounds;
const completeSessionStop = shared_fixtures.completeSessionStop;
const testingBytesContent = shared_fixtures.testingBytesContent;
const configureTestSessionAsk = shared_fixtures.configureTestSessionAsk;
const configureTestSessionWithMode = shared_fixtures.configureTestSessionWithMode;
const expectActivityArguments = shared_fixtures.expectActivityArguments;
const expectActivityOutcome = shared_fixtures.expectActivityOutcome;
const expectOneWork = shared_fixtures.expectOneWork;
const membershipToolSet = shared_fixtures.membershipToolSet;
const membership_records = shared_fixtures.membership_records;
const nextTestingItem = shared_fixtures.nextTestingItem;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const settleTwoActionsForTesting = shared_fixtures.settleTwoActionsForTesting;
const testingSessionReport = shared_fixtures.testingSessionReport;
const testingSessionReportWithProfile = shared_fixtures.testingSessionReportWithProfile;

test "activity fixed admission prefix survives later application and stop" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "activity-config");
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            const empty = try store_core.activityPageForTesting(&storage, request);
            try submitTestMessage(&storage, &tmp, "activity-a", "a", session.slice(), "same");
            try submitTestMessage(&storage, &tmp, "activity-b", "b", session.slice(), "same");
            const queued = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 2), queued.count);
            try std.testing.expect(queued.items[0].value.admission.admission != queued.items[1].value.admission.admission);
            try std.testing.expect(queued.items[0].value.admission.turn == null);
            var admitted = (try storage.admitNextModelAttempt(.{})).?;
            _ = try admitted.permit.consume();
            var stop = try completeSessionStop("activity-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try expectActivityOutcome(&storage, session.slice(), admitted.permit.binding, .stopped, "cancelled");
            request.end = queued.end;
            const frozen = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 2), frozen.count);
            try std.testing.expect(frozen.items[0].value.admission.state == .queued and frozen.items[0].value.admission.turn == null);
            request.end = empty.end;
            try std.testing.expectEqual(@as(usize, 0), (try store_core.activityPageForTesting(&storage, request)).count);
        }
    }.run);
}

test "a Message whose content a database team deleted reads as unavailable on its activity rows, and its neighbour as before" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "gone-activity");
            try submitTestMessage(&storage, &tmp, "gone-activity-a", "gone-activity-a", session.slice(), "deleted words");
            try submitTestMessage(&storage, &tmp, "gone-activity-b", "gone-activity-b", session.slice(), "kept words");
            var admitted = (try storage.admitNextModelAttempt(.{})).?;
            _ = try admitted.permit.consume();
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            const before = try store_core.activityPageForTesting(&storage, request);
            const gone = before.items[0].value.admission.admission;
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=(SELECT content_id FROM admission WHERE admission_id=?1)", .{gone});
            const after = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(before.count, after.count);
            var unavailable: usize = 0;
            for (before.items[0..before.count], after.items[0..after.count]) |was, *now| {
                try std.testing.expectEqual(was.position, now.position);
                try std.testing.expectEqual(was.at, now.at);
                switch (now.value) {
                    .admission, .user => |message| if (message.admission == gone) {
                        try std.testing.expect(message.content == .unavailable);
                        try std.testing.expect(now.body() == .unavailable);
                        var expected = was;
                        switch (expected.value) {
                            inline .admission, .user => |*value| value.content = .unavailable,
                            else => unreachable,
                        }
                        try std.testing.expectEqualDeep(expected, now.*);
                        unavailable += 1;
                        continue;
                    },
                    else => {},
                }
                try std.testing.expectEqualDeep(was, now.*);
            }
            try std.testing.expectEqual(@as(usize, 2), unavailable);
            var kept = false;
            for (after.items[0..after.count]) |item| if (item.value == .admission and item.value.admission.admission != gone) {
                try std.testing.expectEqual(protocol.contentDigest("kept words"), item.value.admission.content.value.text.digest);
                kept = true;
            };
            try std.testing.expect(kept);
        }
    }.run);
}

test "the newest queued Message whose content a database team deleted reads as unavailable in the page's queue" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "gone-queued");
            try submitTestMessage(&storage, &tmp, "gone-queued-a", "gone-queued-a", session.slice(), "kept words");
            try submitTestMessage(&storage, &tmp, "gone-queued-b", "gone-queued-b", session.slice(), "deleted words");
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            const before = try store_core.activityPageForTesting(&storage, request);
            const queued = before.aggregates.?.queued;
            try std.testing.expectEqual(@as(u64, 2), queued.count);
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=(SELECT content_id FROM admission WHERE admission_id=?1)", .{queued.newest_admission});
            const after = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expect(!storage.isFenced());
            var expected = queued;
            expected.newest_content = .unavailable;
            try std.testing.expectEqualDeep(expected, after.aggregates.?.queued);
            try std.testing.expectEqual(before.count, after.count);
            var unavailable: usize = 0;
            for (before.items[0..before.count], after.items[0..after.count]) |was, now| {
                switch (now.value) {
                    .admission => |message| if (message.admission == queued.newest_admission) {
                        try std.testing.expect(message.content == .unavailable);
                        unavailable += 1;
                        continue;
                    } else try std.testing.expectEqual(protocol.contentDigest("kept words"), message.content.value.text.digest),
                    else => {},
                }
                try std.testing.expectEqualDeep(was, now);
            }
            try std.testing.expectEqual(@as(usize, 1), unavailable);
        }
    }.run);
}

test "Activity reads the same items when a Session's next position is far past its history" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "gap");
            try submitTestMessage(&storage, &tmp, "gap-message", "gap-message", session.slice(), "question");
            var requests: [4]protocol.ActivityPage = undefined;
            var before: [requests.len]@TypeOf(try store_core.activityPageForTesting(&storage, requests[0])) = undefined;
            for (&requests, &before, 0..) |*request, *page, i| {
                request.* = .{ .view = if (i < 2) .grouped else .expanded, .direction = if (i % 2 == 0) .forward else .backward };
                try request.session.set(session.slice());
                page.* = try store_core.activityPageForTesting(&storage, request.*);
                try std.testing.expect(page.count > 0);
            }
            try store_testing.handDelete(&storage, "UPDATE session_state SET next_position=4294967296 WHERE session_ref=?1", .{session.slice()});
            for ([_]u64{ 1 << 20, 1 << 31 }) |position| try store_testing.handDelete(&storage, "INSERT INTO session_inbox(target_ref,source_ref,kind,source_id,position) VALUES(?1,'d8mv7p','approval',?2,?2)", .{ session.slice(), position });
            for (requests, before) |request, page| {
                const after = try store_core.activityPageForTesting(&storage, request);
                try std.testing.expectEqualDeep(page.items[0..page.count], after.items[0..after.count]);
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a Turn answer a database team deleted reads as unavailable on its assistant and turn_ended rows, and a private one reads as a damaged Session" {
    try store_testing.forEachEngine(struct {
        const Damage = enum { deleted, private };
        const Kinds = enum { full, assistant, turn_ended };

        fn run(case: *store_testing.Case) !void {
            for ([_]Damage{ .deleted, .private }) |damage| for (std.enums.values(Kinds)) |kinds| damaged(case, damage, kinds) catch |err| {
                std.debug.print("{s} answer on the {s} activity page\n", .{ @tagName(damage), @tagName(kinds) });
                return err;
            };
        }

        fn damaged(case: *store_testing.Case, damage: Damage, kinds: Kinds) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "damaged-outcome");
            try submitTestMessage(&storage, &tmp, "damaged-outcome-message", "damaged-outcome-message", session.slice(), "question");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const items = [_][]const u8{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\",\"n\":0}]}"};
            try settleItemsForTesting(&storage, &tmp, binding, &items, "answer");
            var request: protocol.ActivityPage = .{ .kinds = switch (kinds) {
                .full => .full,
                .assistant => .initOne(.assistant),
                .turn_ended => .initOne(.turn_ended),
            } };
            try request.session.set(session.slice());
            const before = try store_core.activityPageForTesting(&storage, request);
            const answer: content_value.Available = .{ .value = .{ .text = .{ .length = 6, .digest = protocol.contentDigest("answer") } } };
            var answers: usize = 0;
            for (before.items[0..before.count]) |item| switch (item.value) {
                .assistant => |assistant| {
                    try std.testing.expectEqualDeep(answer, assistant.content);
                    answers += 1;
                },
                .turn_ended => |ended| {
                    try std.testing.expectEqualDeep(@as(?content_value.Available, answer), ended.content);
                    answers += 1;
                },
                else => {},
            };
            try std.testing.expectEqual(@as(usize, if (kinds == .full) 2 else 1), answers);
            const content_id = try store_testing.queryU64(&storage, "SELECT outcome_content_id FROM turn WHERE turn_id=1", .{});
            switch (damage) {
                .private => {
                    try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{content_id});
                    try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, request));
                    try std.testing.expect(!storage.isFenced());
                },
                .deleted => {
                    try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
                    const after = try store_core.activityPageForTesting(&storage, request);
                    try std.testing.expect(!storage.isFenced());
                    try std.testing.expectEqual(before.count, after.count);
                    for (before.items[0..before.count], after.items[0..after.count]) |was, *now| {
                        var expected = was;
                        switch (expected.value) {
                            .assistant => |*assistant| assistant.content = .unavailable,
                            .turn_ended => |*ended| ended.content = .unavailable,
                            else => {
                                try std.testing.expectEqualDeep(was, now.*);
                                continue;
                            },
                        }
                        try std.testing.expectEqualDeep(expected, now.*);
                        try std.testing.expect(now.body() == .unavailable);
                        try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = request.session, .position = now.position, .ordinal = now.ordinal }));
                        try std.testing.expect(!storage.isFenced());
                    }
                },
            }
        }
    }.run);
}

test "content a database team deleted reads as unavailable on its tool_result, instruction, skill and AGENTS.md rows, and a private one reads as a damaged Session" {
    try store_testing.forEachEngine(struct {
        const Damage = enum { deleted, private };
        const Target = enum { result, rejection, instruction, skill, agents_md };
        const Kinds = enum { full, own };

        fn run(case: *store_testing.Case) !void {
            for ([_]Damage{ .deleted, .private }) |damage| for (std.enums.values(Target)) |target| for (std.enums.values(Kinds)) |kinds| damaged(case, damage, target, kinds) catch |err| {
                std.debug.print("{s} {s} content on the {s} activity page\n", .{ @tagName(damage), @tagName(target), @tagName(kinds) });
                return err;
            };
        }

        fn kindOf(target: Target) protocol.ActivityItem.Kind {
            return switch (target) {
                .result, .rejection => .tool_result,
                .instruction => .instruction,
                .skill => .skill,
                .agents_md => .agents_md,
            };
        }

        fn isTarget(target: Target, item: *const protocol.ActivityItem) bool {
            if (std.meta.activeTag(item.value) != kindOf(target)) return false;
            return switch (target) {
                .result => item.value.tool_result.presentation.code != .unknown_tool,
                .rejection => item.value.tool_result.presentation.code == .unknown_tool,
                .instruction, .skill, .agents_md => true,
            };
        }

        fn readAll(storage: *Store, request: protocol.ActivityPage, out: *std.ArrayList(protocol.ActivityItem)) !void {
            var cursor = request;
            out.clearRetainingCapacity();
            while (true) {
                const page = try store_core.activityPageForTesting(storage, cursor);
                try out.appendSlice(std.testing.allocator, page.items[0..page.count]);
                if (!page.more) break;
                cursor.end = page.end;
                cursor.position = page.items[page.count - 1].position;
                cursor.ordinal = page.items[page.count - 1].ordinal;
            }
        }

        fn damaged(case: *store_testing.Case, damage: Damage, target: Target, kinds: Kinds) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const create = try completeConfiguration("damaged-kinds-create", "", workspace, "model-a");
            const session = (try storage.configure(&create, .{})).accepted.session;
            try answerTestTurn(&storage, &tmp, session.slice(), "damaged-kinds-first", &.{.{ .encoded = "ok", .decoded = "ok" }});
            var update = try completeConfiguration("damaged-kinds-update", session.slice(), workspace, "model-a");
            update.configuration.instructions = try testingBytesContent(&tmp, "damaged-kinds-instructions", "Damaged instruction text.");
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try store_testing.submitTestMessageBound(&storage, &tmp, "damaged-kinds-input", "damaged-kinds-input", session.slice(), "propose", .{
                .skills = &.{.{ .name = "damaged-skill", .bytes = "damaged skill text" }},
                .agents_md = &.{.{ .directory = "/damaged", .text = "# AGENTS.md instructions for /damaged\n\n<INSTRUCTIONS>\ndamaged agents text\n</INSTRUCTIONS>" }},
            });
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, binding, "damaged-kinds-calls", &.{
                .{ .item_id = "item-1", .name = "bash", .encoded_call_id = "call-A", .decoded_call_id = "call-A", .encoded_arguments = "{\\\"description\\\":\\\"Run a command\\\",\\\"cmd\\\":\\\"one\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Run a command\",\"cmd\":\"one\",\"timeout_ms\":null}" },
                .{ .item_id = "item-2", .name = "unknown_tool", .encoded_call_id = "call-B", .decoded_call_id = "call-B", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            });
            var stop = try completeSessionStop("damaged-kinds-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);

            var request: protocol.ActivityPage = .{ .kinds = switch (kinds) {
                .full => .full,
                .own => .initOne(kindOf(target)),
            } };
            try request.session.set(session.slice());
            var before: std.ArrayList(protocol.ActivityItem) = .empty;
            defer before.deinit(std.testing.allocator);
            var after: std.ArrayList(protocol.ActivityItem) = .empty;
            defer after.deinit(std.testing.allocator);
            try readAll(&storage, request, &before);
            var found: ?protocol.ActivityItem = null;
            for (before.items) |*item| if (isTarget(target, item)) {
                try std.testing.expect(found == null);
                try std.testing.expect(item.body() == .value);
                found = item.*;
            };
            const item = found orelse return error.TestExpectedTargetRow;
            const content_id = (try storage.openActivityContent(&.{ .session = request.session, .position = item.position, .ordinal = item.ordinal })).content_id;
            switch (damage) {
                .private => {
                    try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{content_id});
                    try std.testing.expectError(error.SessionDamaged, readAll(&storage, request, &after));
                    try std.testing.expect(!storage.isFenced());
                },
                .deleted => {
                    try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
                    try readAll(&storage, request, &after);
                    try std.testing.expect(!storage.isFenced());
                    try std.testing.expectEqual(before.items.len, after.items.len);
                    for (before.items, after.items) |was, *now| {
                        if (!isTarget(target, &was)) {
                            try expectSameRow(&was, now);
                            continue;
                        }
                        var expected = was;
                        switch (expected.value) {
                            .tool_result => |*result| result.content = .unavailable,
                            .instruction => |*instruction| instruction.content = .unavailable,
                            .skill => |*skill| skill.content = .unavailable,
                            .agents_md => |*agents_md| agents_md.content = .unavailable,
                            else => unreachable,
                        }
                        try expectSameRow(&expected, now);
                        try std.testing.expect(now.body() == .unavailable);
                        try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = request.session, .position = now.position, .ordinal = now.ordinal }));
                        try std.testing.expect(!storage.isFenced());
                    }
                },
            }
        }

        fn expectSameRow(expected: *const protocol.ActivityItem, actual: *const protocol.ActivityItem) !void {
            var want = expected.*;
            var got = actual.*;
            clearUnused(&want);
            clearUnused(&got);
            try std.testing.expectEqualDeep(want, got);
        }

        fn clearUnused(value: anytype) void {
            const T = @TypeOf(value.*);
            switch (@typeInfo(T)) {
                .@"struct" => |info| {
                    if (comptime @hasField(T, "bytes") and @hasField(T, "len")) {
                        if (comptime @typeInfo(@FieldType(T, "bytes")) == .array) {
                            @memset(value.bytes[value.len..], 0);
                            return;
                        }
                    }
                    inline for (info.field_names) |name| clearUnused(&@field(value, name));
                },
                .@"union" => |info| if (info.tag_type != null) switch (value.*) {
                    inline else => |*payload| clearUnused(payload),
                },
                .optional => if (value.*) |*payload| clearUnused(payload),
                .array => for (value) |*element| clearUnused(element),
                else => {},
            }
        }
    }.run);
}

test "a call field or rejection text a database team deleted reads as unavailable on the activity page and in the Session report, and a private one reads as a damaged Session" {
    try store_testing.forEachEngine(struct {
        const Damage = enum { deleted, private_page, private_report };
        const Target = enum { refused_name, refused_call_id, refused_arguments, refused_rejection, pending_name, pending_call_id, pending_arguments };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Damage)) |damage| for (std.enums.values(Target)) |target| damaged(case, damage, target) catch |err| {
                std.debug.print("{s} {s}\n", .{ @tagName(damage), @tagName(target) });
                return err;
            };
        }

        fn ordinal(target: Target) u64 {
            return switch (target) {
                .pending_name, .pending_call_id, .pending_arguments => 0,
                else => 1,
            };
        }

        fn field(target: Target) ?usize {
            return switch (target) {
                .refused_name, .pending_name => 0,
                .refused_call_id, .pending_call_id => 1,
                .refused_arguments, .pending_arguments => 2,
                .refused_rejection => null,
            };
        }

        fn column(target: Target) []const u8 {
            return switch (target) {
                .refused_name => "name",
                .pending_name => "tool",
                .refused_call_id, .pending_call_id => "call_id",
                .refused_arguments, .pending_arguments => "arguments",
                .refused_rejection => "result",
            };
        }

        fn damaged(case: *store_testing.Case, damage: Damage, target: Target) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "gone-fields-config");
            try submitTestMessage(&storage, &tmp, "gone-fields-input", "gone-fields-input", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, binding, "gone-fields-calls", &.{
                .{ .item_id = "gone-fields-item-0", .name = "bash", .encoded_call_id = "gone-fields-call-0", .decoded_call_id = "gone-fields-call-0", .encoded_arguments = "{\\\"description\\\":\\\"Run a gone command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Run a gone command\",\"cmd\":\"true\",\"timeout_ms\":null}" },
                .{ .item_id = "gone-fields-item-1", .name = "gone_fields_tool", .encoded_call_id = "gone-fields-call-1", .decoded_call_id = "gone-fields-call-1", .encoded_arguments = "{\\\"q\\\":\\\"refused\\\"}", .decoded_arguments = "{\"q\":\"refused\"}" },
            });
            const content_id = try store_testing.queryU64(&storage, "SELECT CASE ?2 WHEN 0 THEN name_content_id WHEN 1 THEN call_id_content_id WHEN 2 THEN arguments_content_id ELSE rejection_content_id END FROM model_output_item WHERE call_ordinal=?1", .{ ordinal(target), @as(u64, field(target) orelse 3) });
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            const before = try store_core.activityPageForTesting(&storage, request);
            switch (damage) {
                .private_page, .private_report => {
                    try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{content_id});
                    if (damage == .private_page)
                        try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, request))
                    else
                        try std.testing.expectError(error.SessionDamaged, testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024));
                    try std.testing.expect(!storage.isFenced());
                },
                .deleted => {
                    try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
                    const after = try store_core.activityPageForTesting(&storage, request);
                    try std.testing.expectEqual(before.count, after.count);
                    for (before.items[0..before.count], after.items[0..after.count]) |was, *now| {
                        var expected = was;
                        if (expected.value == .call and expected.value.call.call_ordinal == ordinal(target)) if (field(target)) |index| {
                            expected.value.call.fields[index] = null;
                            if (index == 0) expected.value.call.tool = null;
                        };
                        if (expected.value == .tool_result and target == .refused_rejection) expected.value.tool_result.content = .unavailable;
                        if (expected.value == .approval_requested and expected.value.approval_requested.call_ordinal == ordinal(target) and field(target) == @as(?usize, 0)) expected.value.approval_requested.tool = null;
                        try std.testing.expectEqualDeep(expected, now.*);
                        const opened = storage.openActivityContent(&.{ .session = request.session, .position = now.position, .ordinal = now.ordinal });
                        const arguments_gone = field(target) == @as(?usize, 2) and switch (now.value) {
                            .call => |call| call.call_ordinal == ordinal(target),
                            .approval_requested => |approval| approval.call_ordinal == ordinal(target),
                            else => false,
                        };
                        if (arguments_gone) try std.testing.expectError(error.ContentNotFound, opened);
                    }
                    try std.testing.expect(!storage.isFenced());

                    const current = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
                    defer std.testing.allocator.free(current);
                    var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, current, .{});
                    defer report.deinit();
                    const row = if (ordinal(target) == 0)
                        report.value.object.get("actions").?.object.get("unresolved").?.array.items
                    else
                        report.value.object.get("rejected_calls").?.object.get("items").?.array.items;
                    try std.testing.expectEqual(@as(usize, 1), row.len);
                    try std.testing.expectEqualStrings("unavailable", row[0].object.get(column(target)).?.object.get("type").?.string);
                    const full = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
                    defer std.testing.allocator.free(full);
                    try std.testing.expect(std.mem.indexOf(u8, full, "{\"type\":\"unavailable\"}") != null);
                    try std.testing.expect(!storage.isFenced());
                },
            }
        }
    }.run);
}

test "a page's rows share their rounds, so a full page takes as many as one row" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "rounds-config");
            try submitTestMessage(&storage, &tmp, "rounds-input", "message", session.slice(), "run tools");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var calls: [17]TestingCall = undefined;
            var names: [17][16]u8 = undefined;
            for (&calls, &names, 0..) |*call, *name, index| {
                const id = try std.fmt.bufPrint(name, "rounds-{d}", .{index});
                call.* = .{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "{}", .decoded_arguments = "{}" };
            }
            try settleCallsForTesting(&storage, &tmp, binding, "rounds-output", &calls);
            var activity: protocol.ActivityPage = .{};
            try activity.session.set(session.slice());
            const full = try pageRounds(&storage, &activity);
            try std.testing.expectEqual(@as(usize, 16), full.count);
            activity.end = try store_testing.queryU64(&storage, "SELECT min(session_position) FROM model_output_item WHERE item_kind=3", .{});
            const small = try pageRounds(&storage, &activity);
            try std.testing.expect(small.count < 16);
            try std.testing.expectEqual(small.rounds, full.rounds);
        }
    }.run);
}

const PageRounds = struct { rounds: u32, count: usize };

fn pageRounds(storage: *Store, activity: *const protocol.ActivityPage) !PageRounds {
    var activity_page: protocol.ActivityFacts = undefined;
    const before = storage.testing_content_work.rounds;
    try storage.activityPage(activity, &activity_page);
    return .{ .rounds = storage.testing_content_work.rounds - before, .count = activity_page.count };
}

test "an activity page reports the queued Messages at its end, until applied or stopped" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "queued-config");
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            try std.testing.expectEqual(@as(protocol.Queued, .{}), (try store_core.activityPageForTesting(&storage, request)).aggregates.?.queued);
            try submitTestMessage(&storage, &tmp, "queued-a", "a", session.slice(), "first");
            try submitTestMessage(&storage, &tmp, "queued-b", "b", session.slice(), "second");
            const waiting = try store_core.activityPageForTesting(&storage, request);
            const first = waiting.items[0];
            const second = waiting.items[1];
            try std.testing.expectEqual(@as(protocol.Queued, .{ .count = 2, .oldest_position = first.position, .newest_admission = second.value.admission.admission, .newest_position = second.position, .newest_content = second.value.admission.content }), waiting.aggregates.?.queued);
            var admitted = (try storage.admitNextModelAttempt(.{})).?;
            _ = try admitted.permit.consume();
            try std.testing.expectEqual(@as(u64, 0), (try store_core.activityPageForTesting(&storage, request)).aggregates.?.queued.count);
            var frozen = request;
            frozen.end = waiting.end;
            try std.testing.expectEqual(waiting.aggregates.?.queued, (try store_core.activityPageForTesting(&storage, frozen)).aggregates.?.queued);
            try submitTestMessage(&storage, &tmp, "queued-c", "c", session.slice(), "third");
            const behind = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(u64, 1), behind.aggregates.?.queued.count);
            try std.testing.expectEqual(behind.end, behind.aggregates.?.queued.oldest_position);
            try std.testing.expectEqual(behind.end, behind.aggregates.?.queued.newest_position);
            var stop = try completeSessionStop("queued-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 0), (try store_core.activityPageForTesting(&storage, request)).aggregates.?.queued.count);
            frozen.end = behind.end;
            try std.testing.expectEqual(behind.aggregates.?.queued, (try store_core.activityPageForTesting(&storage, frozen)).aggregates.?.queued);
        }
    }.run);
}

test "activity queue follows compaction and taken messages" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "queue-compact-config");
            var patch: @import("../../wire_request.zig").ConfigureCommand = .{};
            try patch.key.set("queue-compact-settings");
            patch.session = session;
            patch.configuration.compaction_trigger.state = .value;
            try patch.configuration.compaction_trigger.value.set("1");
            patch.configuration.output_reservation.state = .value;
            try patch.configuration.output_reservation.value.set("1");
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
            try submitTestMessage(&storage, &tmp, "queue-compact-first", "first", session.slice(), "first");
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "provider_failure" }, .ordinary, .{});
            try submitTestMessage(&storage, &tmp, "queue-compact-second", "second", session.slice(), "second");
            const compact = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(historical_domain.ModelOperationKind.compaction, try storage.modelOperationKind(compact));
            var request: protocol.ActivityPage = .{};
            request.session = session;
            const compacting = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(u64, 1), compacting.aggregates.?.queued.count);
            try std.testing.expect(compacting.work.work.state == .working and compacting.work.work.state.working.compaction);
            try submitTestMessage(&storage, &tmp, "queue-compact-third", "third", session.slice(), "third");
            const behind = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(u64, 2), behind.aggregates.?.queued.count);
            try store_testing.settleCompactionForTesting(&storage, &tmp, compact, &.{.compaction});
            const successor = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(historical_domain.ModelOperationKind.assistant_response, try storage.modelOperationKind(successor));
            const answering = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(u64, 0), answering.aggregates.?.queued.count);
            try std.testing.expect(answering.work.work.state == .working and !answering.work.work.state.working.compaction);
            try submitTestMessage(&storage, &tmp, "queue-compact-fourth", "fourth", session.slice(), "fourth");
            try std.testing.expectEqual(@as(u64, 1), (try store_core.activityPageForTesting(&storage, request)).aggregates.?.queued.count);
        }
    }.run);
}

test "every activity row is dated by the fact that owns it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "dated-config");
            const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
            try answerTestTurn(&storage, &tmp, session.slice(), "dated-answer", &answer);
            try submitTestMessage(&storage, &tmp, "dated-input", "dated-input", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, binding, "dated-calls");
            var stop = try completeSessionStop("dated-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try store_testing.exec(&storage, "UPDATE admission SET admitted_at=101;" ++
                "UPDATE conversation_entry SET recorded_at=CASE entry_kind WHEN 1 THEN 102 WHEN 3 THEN 103 ELSE 109 END;" ++
                "UPDATE model_call SET resolved_at=104;" ++
                "UPDATE action_operation SET resolved_at=CASE call_ordinal WHEN 0 THEN 105 ELSE 106 END;" ++
                "UPDATE turn SET outcome_at=107;" ++
                "UPDATE command SET stopped_at=108 WHERE session_ref IS NOT NULL", .{});
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            const page = try store_core.activityPageForTesting(&storage, request);
            var seen: std.EnumSet(std.meta.Tag(protocol.ActivityItem.Value)) = .empty;
            for (page.items[0..page.count]) |item| {
                const expected: u64 = switch (item.value) {
                    .admission => 101,
                    .user => 102,
                    .assistant => 103,
                    .call, .model_call => 104,
                    .tool_result => 106,
                    .turn_ended => 107,
                    .stop => 108,
                    .approval_requested => 104,
                    .hosted_call, .received, .session_changed, .compacted, .instruction, .skill, .agents_md, .reasoning => unreachable,
                };
                try std.testing.expectEqual(expected, item.at);
                seen.insert(item.value);
            }
            try std.testing.expectEqual(@as(usize, 9), seen.count());
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a call made while the Session asks follows with its approval request, and one under bypass has none" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_][]const u8{ "ask", "bypass" }) |mode| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSessionWithMode(&storage, "approval-config", mode);
                try submitTestMessage(&storage, &tmp, "approval-input", "approval-input", session.slice(), "propose");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleTwoActionsForTesting(&storage, &tmp, binding, "approval-calls");
                var request: protocol.ActivityPage = .{};
                try request.session.set(session.slice());
                const page = try store_core.activityPageForTesting(&storage, request);
                var calls: usize = 0;
                var approvals: usize = 0;
                for (page.items[0..page.count], 0..) |item, index| switch (item.value) {
                    .call => calls += 1,
                    .approval_requested => |approval| {
                        approvals += 1;
                        const call = page.items[index - 1];
                        try std.testing.expectEqual(call.position, item.position);
                        try std.testing.expectEqual(@as(u64, 1), item.ordinal);
                        try std.testing.expectEqual(call.value.call.action.?, approval.action);
                        try std.testing.expectEqual(call.value.call.operation, approval.operation);
                        try std.testing.expectEqual(call.value.call.call_ordinal, approval.call_ordinal);
                    },
                    else => {},
                };
                try std.testing.expectEqual(@as(usize, 2), calls);
                try std.testing.expectEqual(@as(usize, if (std.mem.eql(u8, mode, "ask")) 2 else 0), approvals);
                request.kinds = .initOne(.approval_requested);
                const only = try store_core.activityPageForTesting(&storage, request);
                try std.testing.expectEqual(approvals, only.count);
                request.kinds = .full;
                request.direction = .backward;
                const backward = try store_core.activityPageForTesting(&storage, request);
                try std.testing.expectEqual(page.count, backward.count);
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "a Tool Result is dated by its group's last acceptance, even when the clock stepped back" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "stepped-config");
            try submitTestMessage(&storage, &tmp, "stepped-input", "stepped-input", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, binding, "stepped-calls");
            var stop = try completeSessionStop("stepped-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(DISTINCT acceptance_position) FROM action_operation", .{}));
            const latest_acceptance = try store_testing.queryU64(&storage, "SELECT max(acceptance_position) FROM action_operation", .{});
            try store_testing.exec(&storage, "UPDATE action_operation SET resolved_at=" ++
                "CASE WHEN acceptance_position=?1 THEN 100 ELSE 200 END", .{latest_acceptance});
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            const page = try store_core.activityPageForTesting(&storage, request);
            var results: usize = 0;
            for (page.items[0..page.count]) |item| if (item.value == .tool_result) {
                try std.testing.expectEqual(@as(u64, 100), item.at);
                results += 1;
            };
            try std.testing.expectEqual(@as(usize, 2), results);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "queued input is pending from the newer of its admission and the latest outcome, even when the clock stepped back" {
    try store_testing.forEachEngine(struct {
        fn run(store_case: *store_testing.Case) !void {
            for ([_]enum { behind_the_turn, after_the_outcome }{ .behind_the_turn, .after_the_outcome }) |case| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(store_case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "stepped-queue-config");
                switch (case) {
                    .behind_the_turn => {
                        try submitTestMessage(&storage, &tmp, "stepped-queue-first", "stepped-queue-first", session.slice(), "first");
                        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                        try submitTestMessage(&storage, &tmp, "stepped-queue-input", "stepped-queue-input", session.slice(), "queued");
                        var diagnostic: [512]u8 = undefined;
                        const quota: @import("../../transport_policy.zig").Quota = .{ .refusal = .quota, .resets_at = 1792940000 };
                        try storage.settleModelAttemptFailure(binding, .{ .rejected = .{ .code = quota.failureCode(), .diagnostic = quota.format(&diagnostic), .request_id = .{}, .report = .empty } }, .ordinary, .{});
                        try store_testing.exec(&storage, "UPDATE admission SET admitted_at=200 WHERE command_key='stepped-queue-input';UPDATE turn SET outcome_at=100", .{});
                    },
                    .after_the_outcome => {
                        const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
                        try answerTestTurn(&storage, &tmp, session.slice(), "stepped-queue-answer", &answer);
                        try submitTestMessage(&storage, &tmp, "stepped-queue-input", "stepped-queue-input", session.slice(), "queued");
                        try store_testing.exec(&storage, "UPDATE turn SET outcome_at=200;UPDATE admission SET admitted_at=100 WHERE command_key='stepped-queue-input'", .{});
                    },
                }
                try std.testing.expectEqual(@as(u64, 100), try expectOneWork(&storage, &tmp, session.slice(), "pending"));
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "tool label observation trusts admission over damaged call field bytes" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "label-config");
                try submitTestMessage(&storage, &tmp, "label-input", "label-input", session.slice(), "propose");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleTwoActionsForTesting(&storage, &tmp, binding, "label-calls");
                var request: protocol.ActivityPage = .{};
                try request.session.set(session.slice());
                const before = try store_core.activityPageForTesting(&storage, request);
                try store_testing.zeroContent(&storage, "SELECT arguments_content_id FROM model_output_item WHERE call_ordinal IS NOT NULL");
                const report = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .current);
                defer std.testing.allocator.free(report);
                try std.testing.expect(std.mem.indexOf(u8, report, "Run first command") != null);
                const after = try store_core.activityPageForTesting(&storage, request);
                try std.testing.expectEqual(before.aggregates.?.call_activity.total, after.aggregates.?.call_activity.total);
                for (before.aggregates.?.call_activity.entries[0..before.aggregates.?.call_activity.count], after.aggregates.?.call_activity.entries[0..after.aggregates.?.call_activity.count]) |original, observed| {
                    try std.testing.expectEqualStrings(original.presentation.line.?.words.slice(), observed.presentation.line.?.words.slice());
                    try std.testing.expectEqual(original.presentation.code, observed.presentation.code);
                }
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "completed tool labels trust admission while model replay authenticates payload" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "replay-config");
            try submitTestMessage(&storage, &tmp, "replay-input", "replay-input", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, binding, "replay-calls");
            var stop = try completeSessionStop("replay-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            var request: protocol.ActivityPage = .{ .kinds = .initMany(&.{ .user, .assistant, .tool_result, .hosted_call }) };
            try request.session.set(session.slice());
            const before = try store_core.activityPageForTesting(&storage, request);
            try store_testing.zeroContent(&storage, "SELECT name_content_id FROM model_output_item WHERE call_ordinal IS NOT NULL");
            const after = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(before.count, after.count);
            var results: usize = 0;
            for (before.items[0..before.count], after.items[0..after.count]) |original, observed| {
                if (original.value == .tool_result) {
                    results += 1;
                    const presentation = original.value.tool_result.presentation;
                    try std.testing.expectEqualStrings(presentation.line.?.words.slice(), observed.value.tool_result.presentation.line.?.words.slice());
                    try std.testing.expectEqual(presentation.code, observed.value.tool_result.presentation.code);
                }
            }
            try std.testing.expectEqual(@as(usize, 2), results);
            try submitTestMessage(&storage, &tmp, "replay-next", "replay-next", session.slice(), "continue");
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var view: TestingPage = undefined;
            view.open(&storage, next);
            defer view.close();
            const first = (try nextTestingItem(&view, 0)).?;
            try std.testing.expectEqual(HistoricalEntryKind.user, first.kind);
            const call = (try nextTestingItem(&view, first.position)).?;
            try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT min(session_position) FROM model_output_item WHERE item_kind=3", .{}), call.position);
            const name = (try view.openOutput(call.position)).call.?[0];
            var reader: TestingReader = undefined;
            try view.openContent(name, &reader);
            defer reader.close();
            var buffer: [4096]u8 = undefined;
            try std.testing.expectError(error.SessionDamaged, reader.read(0, buffer[0..@intCast(name.length)]));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "live tool activity survives completed Turns and split result pages" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "live-config");
            try submitTestMessage(&storage, &tmp, "live-input", "input", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const window = protocol.CallActivity.max_entries;
            var identities: [window + 4][24]u8 = undefined;
            var calls: [window + 4]TestingCall = undefined;
            for (&calls, &identities, 0..) |*call, *identity, index| {
                const id = try std.fmt.bufPrint(identity, "live-{d}", .{index});
                call.* = .{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "", .decoded_arguments = "" };
            }
            try settleCallsForTesting(&storage, &tmp, binding, "live-calls", &calls);
            var stop = try completeSessionStop("live-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            const page = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expect(page.more);
            try std.testing.expectEqual(page.items[page.count - 1].position, page.aggregates.?.as_of);
            for (page.items[0..page.count]) |item| try std.testing.expect(item.value != .tool_result);
            try std.testing.expectEqual(@as(u64, calls.len), page.aggregates.?.call_activity.total);
            try std.testing.expectEqual(@as(usize, window), page.aggregates.?.call_activity.count);
            for (page.aggregates.?.call_activity.entries, 0..) |entry, index| {
                try std.testing.expectEqual(binding.operation_id, entry.operation);
                try std.testing.expectEqual(@as(u64, calls.len - window + index), entry.ordinal);
                try std.testing.expect(entry.presentation.code == .unknown_tool);
            }
            const last = page.items[page.count - 1];
            request.end = page.end;
            request.position = last.position;
            request.ordinal = last.ordinal;
            const split = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expect(split.more);
            try std.testing.expectEqual(split.items[split.count - 1].position, split.aggregates.?.as_of);
            try std.testing.expectEqual(@as(u64, 11), split.aggregates.?.call_activity.total);
            try std.testing.expectEqual(@as(u64, 9), split.aggregates.?.call_activity.entries[0].ordinal);
            const split_last = split.items[split.count - 1];
            request.position = split_last.position;
            request.ordinal = split_last.ordinal;
            const finished = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expect(!finished.more);
            try std.testing.expectEqual(finished.end, finished.aggregates.?.as_of);
            try std.testing.expectEqual(@as(u64, 0), finished.aggregates.?.call_activity.total);
            var grouped = request;
            grouped.view = .grouped;
            grouped.limit = 1;
            const remaining = try store_core.activityPageForTesting(&storage, grouped);
            try std.testing.expectEqual(11, ActivityRow.at(&remaining, 0).steps.count);
            try std.testing.expectEqual(split_last.ordinal + 1, ActivityRow.at(&remaining, 0).steps.first.ordinal);
            try std.testing.expectEqual(calls.len, ActivityRow.at(&remaining, 0).steps.last.ordinal);
            try std.testing.expectEqual(0, remaining.aggregates.?.call_activity.total);
            grouped.end = split_last.position - 1;
            grouped.position = 0;
            grouped.ordinal = null;
            grouped.direction = .backward;
            const partial = try store_core.activityPageForTesting(&storage, grouped);
            try std.testing.expectEqual(calls.len, partial.aggregates.?.call_activity.total);
            try std.testing.expectEqual(partial.count, ActivityRow.count(&partial));
            request.position = 0;
            request.ordinal = null;
            request.direction = .backward;
            const opening = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(opening.end, opening.aggregates.?.as_of);
            try std.testing.expectEqual(@as(u64, 0), opening.aggregates.?.call_activity.total);

            try submitTestMessage(&storage, &tmp, "live-new", "new", session.slice(), "propose again");
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, next, "live-new-calls");
            request.direction = .forward;
            request.position = finished.end;
            const frozen = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 0), frozen.count);
            try std.testing.expectEqual(@as(u64, 2), frozen.aggregates.?.call_activity.total);
            try std.testing.expectEqual(next.operation_id, frozen.aggregates.?.call_activity.entries[0].operation);
            for ([_]protocol.ActivityPage.Kinds{ .initOne(.admission), .initMany(&.{ .admission, .user }) }) |kinds| for ([_]@TypeOf(request.direction){ .forward, .backward }) |direction| {
                var narrowed: protocol.ActivityPage = .{ .kinds = kinds, .direction = direction, .limit = 1 };
                try narrowed.session.set(session.slice());
                try std.testing.expect((try store_core.activityPageForTesting(&storage, narrowed)).aggregates == null);
            };
        }
    }.run);
}

test "a full page of delivered Messages keeps the latest calls and counts every later Operation" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "page-config");
            for (0..protocol.ActivityPage.items) |index| {
                var buf: [24]u8 = undefined;
                const key = try std.fmt.bufPrint(&buf, "ask-{d}", .{index});
                try submitTestMessage(&storage, &tmp, key, key, session.slice(), "question");
            }
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            var operations: [33]u64 = undefined;
            for (&operations, 1..) |*operation, total| {
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                operation.* = binding.operation_id;
                var buf: [24]u8 = undefined;
                const id = try std.fmt.bufPrint(&buf, "call-{d}", .{total});
                try settleCallsForTesting(&storage, &tmp, binding, id, &.{.{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "{}", .decoded_arguments = "{}" }});
                switch (total) {
                    16, 17, 32, 33 => {},
                    else => continue,
                }
                request.position = try store_testing.queryU64(&storage, "SELECT min(session_position)-1 FROM conversation_entry WHERE entry_kind=1", .{});
                const page = try store_core.activityPageForTesting(&storage, request);
                try std.testing.expect(!storage.isFenced());
                try std.testing.expect(page.more);
                try std.testing.expectEqual(protocol.ActivityPage.items, page.count);
                for (page.items) |item| try std.testing.expect(item.value == .user);
                const aggregates = &page.aggregates.?;
                try std.testing.expectEqual(page.items[page.count - 1].position, aggregates.as_of);
                const calls = &aggregates.call_activity;
                try std.testing.expectEqual(total, calls.total);
                try std.testing.expectEqual(protocol.CallActivity.max_entries, calls.count);
                for (calls.entries, operations[total - calls.count .. total]) |entry, expected| {
                    try std.testing.expectEqual(expected, entry.operation);
                    try std.testing.expectEqual(0, entry.ordinal);
                    try std.testing.expect(entry.presentation.code == .unknown_tool);
                }
            }
        }
    }.run);
}

test "live tool activity counts calls past the sixteenth Operation" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "ops-config");
            try submitTestMessage(&storage, &tmp, "ops-input", "input", session.slice(), "propose");
            var first: u64 = 0;
            for (0..32) |index| {
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                if (index == 0) first = binding.operation_id;
                var identity: [24]u8 = undefined;
                const id = try std.fmt.bufPrint(&identity, "ops-{d}", .{index});
                var prefix: [24]u8 = undefined;
                const calls = [_]TestingCall{.{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "", .decoded_arguments = "" }};
                try settleCallsForTesting(&storage, &tmp, binding, try std.fmt.bufPrint(&prefix, "ops-calls-{d}", .{index}), &calls);
            }
            var stop = try completeSessionStop("ops-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            const page = try store_core.activityPageForTesting(&storage, request);
            const after = try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE acceptance_position>?1", .{page.items[page.count - 1].position});
            try std.testing.expect(after > protocol.CallActivity.max_entries);
            try std.testing.expectEqual(after, page.aggregates.?.call_activity.total);
            try std.testing.expectEqual(@as(usize, protocol.CallActivity.max_entries), page.aggregates.?.call_activity.count);
            try std.testing.expect(page.aggregates.?.call_activity.entries[0].operation > first);
        }
    }.run);
}

test "the Current report's resolved and rejected calls carry their group's publication" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "publication-config");
            try submitTestMessage(&storage, &tmp, "publication-input", "input", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{
                .{
                    .item_id = "publication-item-0",
                    .name = "bash",
                    .encoded_call_id = "publication-call-0",
                    .decoded_call_id = "publication-call-0",
                    .encoded_arguments = "{\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
                    .decoded_arguments = "{\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}",
                },
                .{ .item_id = "publication-item-1", .name = "other", .encoded_call_id = "publication-call-1", .decoded_call_id = "publication-call-1", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            };
            try settleCallsForTesting(&storage, &tmp, binding, "publication-calls", &calls);
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation", .{}), .decision = .allow_once };
            try allow.key.set("publication-allow");
            try allow.session.set(session.slice());
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            const action = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
            _ = try storage.settleActionAttempt(action, .succeeded, "Bash succeeded.", .{});
            const group = try store_testing.queryU64(&storage, "SELECT max(acceptance_position) FROM action_operation", .{});
            try std.testing.expect(group > try store_testing.queryU64(&storage, "SELECT acceptance_position FROM model_output_item WHERE rejection_code IS NOT NULL", .{}));

            const bytes = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
            defer std.testing.allocator.free(bytes);
            var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer report.deinit();
            const resolved = report.value.object.get("actions").?.object.get("resolved").?.array.items;
            const rejected = report.value.object.get("rejected_calls").?.object.get("items").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), resolved.len);
            try std.testing.expectEqual(@as(usize, 1), rejected.len);
            var expected: [20]u8 = undefined;
            const position = try std.fmt.bufPrint(&expected, "{d}", .{group});
            for ([_]std.json.Value{ resolved[0], rejected[0] }) |row| {
                const published = row.object.get("presentation").?.object.get("publication_position").?;
                try std.testing.expectEqualStrings(position, switch (published) {
                    .string => |text| text,
                    else => return error.TestUnexpectedResult,
                });
            }
        }
    }.run);
}

test "a web search call shows as its line, in the conversation and the activity, at its own position" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "search-config");
            try submitTestMessage(&storage, &tmp, "search-input", "search-key", session.slice(), "what changed?");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleItemsForTesting(&storage, &tmp, binding, &.{
                "{\"type\":\"web_search_call\",\"id\":\"ws1\",\"status\":\"completed\",\"action\":{\"type\":\"search\",\"query\":\"zig\\n0.17 \\\"notes\\\"\",\"queries\":[\"zig\\n0.17 \\\"notes\\\"\",\"second \\u00e9\"]}}",
                "{\"type\":\"web_search_call\",\"id\":\"ws2\",\"status\":\"failed\",\"action\":{\"type\":\"open_page\",\"url\":\"https://www.ziglang.org/x\"}}",
                "{\"type\":\"web_search_call\",\"id\":\"ws3\",\"action\":{\"type\":\"find_in_page\",\"url\":\"ziglang.org\",\"pattern\":\"Io\"}}",
                "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}",
            }, "done");
            try expectFeedParity(&storage, session.slice());
            const expected = [_]struct { []const u8, protocol.ToolPresentation.Code }{
                .{ "Find “Io” in ziglang.org", .succeeded },
                .{ "Open ziglang.org/x", .failed },
                .{ "Search “zig 0.17 \"notes\"”", .succeeded },
            };
            var request: protocol.ActivityPage = .{ .direction = .backward, .kinds = .initMany(&.{ .user, .assistant, .tool_result, .hosted_call }) };
            try request.session.set(session.slice());
            const page = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 5), page.count);
            try std.testing.expect(page.items[0].value == .assistant);
            for (page.items[1..4], expected, 0..) |item, want, index| {
                try std.testing.expect(item.value == .hosted_call);
                try std.testing.expectEqual(@as(u64, 0), item.ordinal);
                try std.testing.expectEqual(page.items[0].position - 1 - index, item.position);
                const presentation = item.value.hosted_call.presentation;
                try std.testing.expectEqualStrings(want[0], presentation.line.?.words.slice());
                try std.testing.expectEqual(want[1], presentation.code);
                try std.testing.expectEqual(item.position, presentation.publication_position.?);
            }
            try std.testing.expect(page.items[4].value == .user);
            request.end = page.end;
            request.position = page.items[2].position;
            request.ordinal = page.items[2].ordinal;
            const older = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 2), older.count);
            try std.testing.expectEqualStrings(expected[2][0], older.items[0].value.hosted_call.presentation.line.?.words.slice());

            const Facts = struct { kind: @import("../../hosted_action.zig").HostedAction, targets: []const []const u8, pattern: ?[]const u8 = null };
            const facts = [_]Facts{
                .{ .kind = .find_in_page, .targets = &.{"ziglang.org"}, .pattern = "Io" },
                .{ .kind = .open_page, .targets = &.{"https://www.ziglang.org/x"} },
                .{ .kind = .search, .targets = &.{ "zig\n0.17 \"notes\"", "second é" } },
            };
            const activity = try store_core.activityPageForTesting(&storage, .{ .session = request.session, .direction = .backward });
            var calls: usize = 0;
            for (activity.items[0..activity.count]) |item| if (item.value == .hosted_call) {
                const want = expected[calls];
                const hosted = item.value.hosted_call;
                try std.testing.expectEqual(page.items[1 + calls].position, item.position);
                try std.testing.expectEqualStrings(want[0], hosted.presentation.line.?.words.slice());
                try std.testing.expectEqual(want[1], hosted.presentation.code);
                try std.testing.expectEqual(facts[calls].kind, hosted.action.kind);
                try std.testing.expectEqual(@as(u64, facts[calls].targets.len), hosted.action.targets_total);
                try std.testing.expectEqual(facts[calls].targets.len, hosted.action.targets.served().len);
                try std.testing.expectEqual(facts[calls].pattern != null, hosted.action.pattern != null);
                var strings: [3][]const u8 = undefined;
                @memcpy(strings[0..facts[calls].targets.len], facts[calls].targets);
                var held = facts[calls].targets.len;
                if (facts[calls].pattern) |pattern| {
                    strings[held] = pattern;
                    held += 1;
                }
                for (strings[0..held], 0..) |text, field| {
                    var reader: content_domain.ContentReader = undefined;
                    reader.open(try storage.openActivityContent(&.{ .session = request.session, .position = item.position, .field = @intCast(field) }));
                    defer reader.close();
                    var bytes: [64]u8 = undefined;
                    const count = try reader.read(0, &bytes);
                    try std.testing.expectEqualStrings(text, bytes[0..count]);
                }
                try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = request.session, .position = item.position, .field = @intCast(held) }));
                calls += 1;
            };
            try std.testing.expectEqual(@as(usize, 3), calls);
            try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = request.session, .position = page.items[1].position, .ordinal = 1 }));
        }
    }.run);
}

fn settleHostedItems(storage: *Store, tmp: *std.testing.TmpDir, items: []const []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    const session = try configureTestSession(storage, "hosted-config");
    try submitTestMessage(storage, tmp, "hosted-input", "hosted-key", session.slice(), "search");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var all: [4][]const u8 = undefined;
    @memcpy(all[0..items.len], items);
    all[items.len] = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}";
    try settleItemsForTesting(storage, tmp, binding, all[0 .. items.len + 1], "done");
    return session;
}

fn manyQueries(arena: std.mem.Allocator, count: usize) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("{\"type\":\"web_search_call\",\"id\":\"many");
    try out.writer.print("{d}", .{count});
    try out.writer.writeAll("\",\"action\":{\"type\":\"search\",\"queries\":[");
    for (0..count) |index| try out.writer.print("{s}\"q{d}\"", .{ if (index == 0) "" else ",", index });
    try out.writer.writeAll("]}}");
    return out.written();
}

test "a web search that names many targets serves the first eight, keeps up to sixty-four and opens only what it serves" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            const counts = [_]usize{ 9, 64, 70 };
            const kept = [_]u64{ 9, 64, 64 };
            var items: [counts.len][]const u8 = undefined;
            for (counts, &items) |count, *item| item.* = try manyQueries(arena, count);
            const session = try settleHostedItems(&storage, &tmp, &items);
            try store_testing.exec(&storage, "INSERT INTO model_output_page(operation_id,item_ordinal,first_ordinal,item_parts) SELECT source_operation_id,source_item_ordinal,0,item_parts FROM conversation_entry WHERE source_item_ordinal=1", .{});
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM conversation_entry WHERE source_item_ordinal=1", .{});
            const activity = try store_core.activityPageForTesting(&storage, .{ .session = session, .direction = .backward });
            var seen: usize = 0;
            for (activity.items[0..activity.count]) |item| switch (item.value) {
                .hosted_call => |hosted| {
                    const which = counts.len - 1 - seen;
                    try std.testing.expectEqual(kept[which], hosted.action.targets_total);
                    try std.testing.expectEqual(@as(usize, 8), hosted.action.targets.served().len);
                    try std.testing.expectEqual(@as(usize, 8), item.body().hosted.refs().len);
                    for ([_]u8{ 0, 7 }) |field| {
                        var expected: [8]u8 = undefined;
                        const text = try std.fmt.bufPrint(&expected, "q{d}", .{field});
                        var reader: content_domain.ContentReader = undefined;
                        reader.open(try storage.openActivityContent(&.{ .session = session, .position = item.position, .field = field }));
                        defer reader.close();
                        var bytes: [8]u8 = undefined;
                        const count = try reader.read(0, &bytes);
                        try std.testing.expectEqualStrings(text, bytes[0..count]);
                    }
                    try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = session, .position = item.position, .field = 8 }));
                    seen += 1;
                },
                .assistant => {
                    try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = session, .position = item.position, .ordinal = item.ordinal, .field = 1 }));
                    var reader: content_domain.ContentReader = undefined;
                    reader.open(try storage.openActivityContent(&.{ .session = session, .position = item.position, .ordinal = item.ordinal }));
                    defer reader.close();
                    var bytes: [8]u8 = undefined;
                    try std.testing.expectEqualStrings("done", bytes[0..try reader.read(0, &bytes)]);
                },
                else => {},
            };
            try std.testing.expectEqual(counts.len, seen);
        }
    }.run);
}

test "a hosted search whose saved facts cannot have come from a settlement reads as a damaged Session, and the Store stays open" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Corruption = struct { name: []const u8, sql: [:0]const u8, target: ?[]const u8 = null };
            const mutations = [_]Corruption{
                .{ .name = "an action of none that holds targets", .sql = "UPDATE model_output_item SET hosted_action=0 WHERE item_ordinal=0 AND item_kind=5" },
                .{ .name = "an action of none that holds a pattern", .sql = "UPDATE model_output_item SET hosted_action=0 WHERE item_ordinal=1 AND item_kind=5" },
                .{ .name = "a content part in the target list", .sql = "UPDATE conversation_entry SET item_parts='[[0,1,0,null,null,1]]' WHERE source_item_ordinal=0" },
                .{ .name = "a gap before the first target", .sql = "UPDATE conversation_entry SET item_parts='[[1,3,0,null,null,1]]' WHERE source_item_ordinal=0" },
                .{ .name = "a gap between targets", .sql = "UPDATE conversation_entry SET item_parts='[[0,3,0,null,null,1],[2,3,0,null,null,2]]' WHERE source_item_ordinal=0" },
                .{ .name = "a gap past the served targets", .sql = "UPDATE model_output_page SET item_parts='[[33,3,0,null,null,1]]' WHERE first_ordinal=32" },
                .{ .name = "a missing first page", .sql = "UPDATE conversation_entry SET item_parts=NULL WHERE source_item_ordinal=2" },
                .{ .name = "a private first target", .sql = "UPDATE content SET private=1 WHERE digest=?1", .target = "first-target" },
                .{ .name = "a private later target", .sql = "UPDATE content SET private=1 WHERE digest=?1", .target = "second-target" },
                .{ .name = "a non-inline first target", .sql = "UPDATE content SET form=1 WHERE digest=?1", .target = "first-target" },
                .{ .name = "a non-inline later target", .sql = "UPDATE content SET form=1 WHERE digest=?1", .target = "second-target" },
                .{ .name = "a private pattern", .sql = "UPDATE content SET private=1 WHERE content_id IN (SELECT hosted_pattern_content_id FROM model_output_item WHERE item_ordinal=1 AND item_kind=5)" },
                .{ .name = "a non-inline pattern", .sql = "UPDATE content SET form=1 WHERE content_id IN (SELECT hosted_pattern_content_id FROM model_output_item WHERE item_ordinal=1 AND item_kind=5)" },
                .{ .name = "more targets than an item may hold", .sql = "INSERT INTO model_output_page(operation_id,item_ordinal,first_ordinal,item_parts) SELECT operation_id,item_ordinal,64,'[[64,3,0,null,null,1]]' FROM model_output_item WHERE item_ordinal=2 AND item_kind=5" },
            };
            var seed_tmp = std.testing.tmpDir(.{});
            defer seed_tmp.cleanup();
            var seed: Store = undefined;
            try store_testing.testingStore(case, &seed, &seed_tmp, std.testing.io);
            defer seed.close() catch unreachable;
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const session = try settleHostedItems(&seed, &seed_tmp, &.{
                "{\"type\":\"web_search_call\",\"id\":\"ws1\",\"action\":{\"type\":\"search\",\"queries\":[\"first-target\",\"second-target\"]}}",
                "{\"type\":\"web_search_call\",\"id\":\"ws2\",\"action\":{\"type\":\"find_in_page\",\"url\":\"site.example\",\"pattern\":\"the-pattern\"}}",
                try manyQueries(memory.allocator(), 64),
            });
            inline for (mutations) |mutation| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.StoreFork.openCurrent(case, &seed, &seed_tmp, &storage, &tmp);
                defer storage.close() catch unreachable;
                const whole = try store_core.activityPageForTesting(&storage, .{ .session = session, .direction = .backward });
                try std.testing.expect(whole.count >= 3);
                if (mutation.target) |target| {
                    try store_testing.withoutForeignKeys(&storage, mutation.sql, .{store_testing.Blob{ .bytes = &protocol.contentDigest(target) }});
                } else try store_testing.withoutForeignKeys(&storage, mutation.sql, .{});
                std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, .{ .session = session, .direction = .backward })) catch |err| {
                    std.debug.print("corruption not refused: {s}\n", .{mutation.name});
                    return err;
                };
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "a hosted target or pattern a database team deleted reads as unavailable, and the rest of the call as before" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try settleHostedItems(&storage, &tmp, &.{
                "{\"type\":\"web_search_call\",\"id\":\"ws1\",\"action\":{\"type\":\"search\",\"queries\":[\"first-target\",\"second-target\",\"second-target\"]}}",
                "{\"type\":\"web_search_call\",\"id\":\"ws2\",\"action\":{\"type\":\"find_in_page\",\"url\":\"site.example\",\"pattern\":\"the-pattern\"}}",
            });
            const first = try store_testing.queryU64(&storage, "SELECT content_id FROM content WHERE digest=?1", .{store_testing.Blob{ .bytes = &protocol.contentDigest("first-target") }});
            const pattern = try store_testing.queryU64(&storage, "SELECT hosted_pattern_content_id FROM model_output_item WHERE item_ordinal=1 AND item_kind=5", .{});
            for ([_]u64{ first, pattern }) |content_id| {
                if (storage.kind() == .mysql) try store_testing.withoutForeignKeys(&storage, "UPDATE content SET head=NULL WHERE content_id=?1", .{content_id});
                try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
            }
            const activity = try store_core.activityPageForTesting(&storage, .{ .session = session, .direction = .backward });
            var seen: usize = 0;
            for (activity.items[0..activity.count]) |item| switch (item.value) {
                .hosted_call => |hosted| switch (hosted.action.kind) {
                    .search => {
                        const served = hosted.action.targets.served();
                        try std.testing.expectEqual(@as(usize, 3), served.len);
                        try std.testing.expect(served[0] == .unavailable);
                        try std.testing.expectEqual(@as(u64, "second-target".len), served[1].text.length);
                        try std.testing.expectEqualDeep(served[1], served[2]);
                        try std.testing.expectEqual(@as(usize, 2), item.body().hosted.refs().len);
                        try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = session, .position = item.position, .field = 0 }));
                        var reader: content_domain.ContentReader = undefined;
                        reader.open(try storage.openActivityContent(&.{ .session = session, .position = item.position, .field = 1 }));
                        defer reader.close();
                        var bytes: [16]u8 = undefined;
                        try std.testing.expectEqualStrings("second-target", bytes[0..try reader.read(0, &bytes)]);
                        seen += 1;
                    },
                    .find_in_page => {
                        try std.testing.expect(hosted.action.pattern.? == .unavailable);
                        try std.testing.expectEqual(@as(usize, 1), hosted.action.targets.served().len);
                        try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = session, .position = item.position, .field = 1 }));
                        seen += 1;
                    },
                    else => return error.TestUnexpectedResult,
                },
                else => {},
            };
            try std.testing.expectEqual(@as(usize, 2), seen);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a hosted action outside the four kinds cannot be saved" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            _ = try settleHostedItems(&storage, &tmp, &.{"{\"type\":\"web_search_call\",\"id\":\"ws1\",\"action\":{\"type\":\"search\",\"query\":\"zig\"}}"});
            const refused = if (store_testing.exec(&storage, "UPDATE model_output_item SET hosted_action=4 WHERE item_kind=5", .{})) |_| false else |_| true;
            try std.testing.expect(refused);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT hosted_action FROM model_output_item WHERE item_kind=5", .{}));
        }
    }.run);
}

fn hostedBefore96() old_store.Start {
    @setEvalBranchQuota(100_000);
    return .{ .format = 95, .sql = old_store.FormatSql.neutral(
        "UPDATE session SET next_position=8 WHERE session_ref='d8mv7p';" ++
            "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,description,call_failed) " ++
            "VALUES(1,1,'d8mv7p',6,5,1,X'0000000000000000000000000000000000000000000000000000000000000001',0,0,4,0,'Search the old sentence',0)," ++
            "(1,2,'d8mv7p',7,5,1,X'0000000000000000000000000000000000000000000000000000000000000002',0,0,4,0,'Search the old failed sentence',1);",
    ) };
}

test "the step to format 96 reads a search saved as a sentence as a search with no facts" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const start = comptime hostedBefore96();
            try old_store.openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT hosted_action FROM model_output_item WHERE item_kind=5", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE (hosted_action IS NOT NULL)<>(item_kind=5)", .{}));
            var request: protocol.ActivityPage = .{};
            try request.session.set("d8mv7p");
            const page = try store_core.activityPageForTesting(&storage, .{ .session = request.session, .direction = .backward });
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE item_kind=5 AND hosted_action=0", .{}));
            var seen: usize = 0;
            for (page.items[0..page.count]) |item| if (item.value == .hosted_call) {
                const hosted = item.value.hosted_call;
                try std.testing.expectEqualStrings("Search the web", hosted.presentation.line.?.words.slice());
                try std.testing.expectEqual(if (item.position == 7) protocol.ToolPresentation.Code.failed else .succeeded, hosted.presentation.code);
                try std.testing.expect(hosted.action.kind == .none);
                try std.testing.expectEqual(@as(u64, 0), hosted.action.targets_total);
                try std.testing.expectEqual(@as(usize, 0), hosted.action.targets.served().len);
                try std.testing.expect(hosted.action.pattern == null);
                try std.testing.expect(item.body() == .none);
                try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = request.session, .position = item.position }));
                seen += 1;
            };
            try std.testing.expectEqual(@as(usize, 2), seen);
        }
    }.run);
}

test "an answer and a tool call upgraded from format 196 read from their output items" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try old_store.openAt(case, &storage, &tmp, std.testing.io, &.{ .format = 196, .sql = .neutral("UPDATE conversation_entry SET content_id=2,item_phase=1 WHERE entry_kind=3;") });
            defer storage.close() catch unreachable;
            try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE entry_kind IN (3,6) AND content_id IS NULL", .{}));
            var answered: protocol.ActivityPage = .{ .kinds = .initOne(.assistant) };
            try answered.session.set("d8mv7p");
            const page = try store_core.activityPageForTesting(&storage, answered);
            try std.testing.expectEqual(@as(usize, 1), page.count);
            const item = page.items[0];
            var reader: content_domain.ContentReader = undefined;
            reader.open(try storage.openActivityContent(&.{ .session = answered.session, .position = item.position, .ordinal = item.ordinal }));
            defer reader.close();
            var bytes: [32]u8 = undefined;
            try std.testing.expectEqualStrings("hello\nworld", bytes[0..try reader.read(0, &bytes)]);
            var called: protocol.ActivityPage = .{};
            try called.session.set("brhkcj");
            try expectCallWords(&storage, called, "Run second command");
        }
    }.run);
}

test "stop selections, forwarded rows and import numbers upgraded from format 197 keep answering" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try old_store.openAt(case, &storage, &tmp, std.testing.io, &.{ .format = 197, .sql = .neutral("INSERT INTO action_stop(stop_key,source_action_id,target_action_id) VALUES('a/2',2,1);" ++
                "UPDATE action_operation SET attempt_ordinal=1,attempt_at=1793781720 WHERE action_id=1;" ++
                "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position) VALUES(9,'rhvzwc','brhkcj','approval',1,2),(3,'rhvzwc','brhkcj','approval',2,3),(4,'rhvzwc','d8mv7p','ending',1,4);" ++
                "UPDATE session SET import_id=5,import_source_system='pi-durable',import_source_version='1',import_source_id='done',import_transcript_version=1,import_next_ordinal=0,import_sealed_at=1 WHERE session_ref='d8mv7p';" ++
                "UPDATE session_state SET next_position=5 WHERE session_ref='rhvzwc';") });
            defer storage.close() catch unreachable;
            try std.testing.expectEqual(@as(u64, 5), try store_testing.queryU64(&storage, "SELECT import_id_mark FROM store_lane WHERE lane=0", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_stop WHERE source_action_id=2 AND target_action_id=1", .{}));
            const stopped = try storage.actionSupersededByStop(.{ .session = "brhkcj".*, .turn_id = 2, .parent_operation_id = 2, .action_id = 1 });
            try std.testing.expectEqualStrings("rui.core/action-stop", stopped.?.command_key.slice());
            try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE target_ref='rhvzwc' AND (position=2 AND source_id=1 AND kind='approval' OR position=3 AND source_id=2 AND kind='approval' OR position=4 AND source_id=1 AND kind='ending')", .{}));
            var request: protocol.ActivityPage = .{ .kinds = .initOne(.approval_requested) };
            try request.session.set("rhvzwc");
            const forwarded = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 2), forwarded.count);
            for (forwarded.items[0..2], [_]u64{ 1, 2 }, [_]u64{ 2, 3 }) |item, action, position| {
                try std.testing.expectEqual(action, item.value.approval_requested.action);
                try std.testing.expectEqual(position, item.position);
            }
        }
    }.run);
}

test "a Store from format 197 opens and imports although its only import number is damaged" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try old_store.openAt(case, &storage, &tmp, std.testing.io, &.{ .format = 197, .sql = .neutral("UPDATE session SET import_id=-5 WHERE session_ref='d8mv7p';") });
            defer storage.close() catch unreachable;
            const session = try store_testing.configureTestSession(&storage, "import-after-damage");
            const begun = (try storage.beginHistoryImport(session.slice(), .{ .system = "pi-durable", .version = "1.6.0", .id = "next" }, 1, .{})).begun;
            try std.testing.expectEqual(@as(u64, 1), begun.import_id);
        }
    }.run);
}

fn callLines97() old_store.Start {
    return .{ .format = 97, .sql = .{ .per_engine = .{
        .sqlite = "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(100,X'2d872b97bcf4ee4694ca276ffe13d096a379706db977b411cd9a8c0f1fa011c8',13,0,X'6d6573736167655f6167656e74'),(101,X'0d38ecfd3259949a32faa2b7729ae39148750e83cca4a0477d1499c5f439c5b5',15,0,X'726561645f7472616e736372697074'),(102,X'59bdea1dc6d57f7e3449c2e9e2d80fcc83236681969ac401ccec2e5adbb99c9e',10,0,X'66657463685f70616765'),(103,X'19def275b4f6517f179272b70ba3c7bc3fd56069c4f50b04c0b8811d1d9693dd',10,0,X'66696e645f746f6f6c73'),(104,X'504f3efb93f8334c0c667ca164d6be548cc14d583d8f04cd037eb5e8861310ab',6,0,X'63616c6c2d30'),(105,X'6eb3318760b251c70e4da6f829f65508c756e4932ac1fb77c884210f43d3274c',6,0,X'63616c6c2d31'),(106,X'9f183c02ba21bb6312bfb58c5372fc8784e96e4e3904abf11d80e7e05d0ab92b',6,0,X'63616c6c2d32'),(107,X'a65a971eb71791a3de3c80887dbbe37a100a8870d66ab594eab25acc90b2858a',6,0,X'63616c6c2d33'),(108,X'960fb5898e77f51790604f705eacbde5f1a1b90a7539515906d737b62085a751',6,0,X'63616c6c2d34'),(109,X'ae305eb6f9697fbb744602086e4ca27648b6e090cff0db9602922d9dfa20381e',6,0,X'63616c6c2d35');" ++
            "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(110,X'261cbf342cfe9ed87658daa6c6414c02739fab9be8f85bc18a3cf0b30d8e1b92',6,0,X'63616c6c2d36');" ++
            "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,extras_content_id,part_count) VALUES" ++
            "(2,2,'brhkcj',6,3,1,X'0000000000000000000000000000000000000000000000000000000000000021',0,7,0),(2,3,'brhkcj',7,3,1,X'0000000000000000000000000000000000000000000000000000000000000022',0,7,0),(2,4,'brhkcj',8,3,1,X'0000000000000000000000000000000000000000000000000000000000000023',0,7,0),(2,5,'brhkcj',9,3,1,X'0000000000000000000000000000000000000000000000000000000000000024',0,7,0),(2,6,'brhkcj',10,3,1,X'0000000000000000000000000000000000000000000000000000000000000025',0,7,0),(2,7,'brhkcj',11,3,1,X'0000000000000000000000000000000000000000000000000000000000000026',0,7,0),(2,8,'brhkcj',12,3,1,X'0000000000000000000000000000000000000000000000000000000000000027',0,7,0);" ++
            "UPDATE session SET next_position=13 WHERE session_ref='brhkcj';" ++
            "INSERT INTO model_tool_call(operation_id,session_ref,call_ordinal,item_ordinal,name_content_id,call_id_content_id,arguments_content_id,description,field_metadata,action_kind) VALUES(2,'brhkcj',2,2,100,104,100,'Message d8mv7p',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1),(2,'brhkcj',3,3,101,105,101,'Read d8mv7p''s transcript',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1),(2,'brhkcj',4,4,101,106,101,'Read own transcript',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1),(2,'brhkcj',5,5,102,107,102,'Fetch the docs page',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1),(2,'brhkcj',6,6,102,108,102,'fetch_page',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1),(2,'brhkcj',7,7,103,109,103,'Find tools',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1),(2,'brhkcj',8,8,9,110,9,'bash',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1);",
        .mysql = "INSERT INTO content(content_id,digest,byte_length,private) VALUES(100,X'2d872b97bcf4ee4694ca276ffe13d096a379706db977b411cd9a8c0f1fa011c8',13,0),(101,X'0d38ecfd3259949a32faa2b7729ae39148750e83cca4a0477d1499c5f439c5b5',15,0),(102,X'59bdea1dc6d57f7e3449c2e9e2d80fcc83236681969ac401ccec2e5adbb99c9e',10,0),(103,X'19def275b4f6517f179272b70ba3c7bc3fd56069c4f50b04c0b8811d1d9693dd',10,0),(104,X'504f3efb93f8334c0c667ca164d6be548cc14d583d8f04cd037eb5e8861310ab',6,0),(105,X'6eb3318760b251c70e4da6f829f65508c756e4932ac1fb77c884210f43d3274c',6,0),(106,X'9f183c02ba21bb6312bfb58c5372fc8784e96e4e3904abf11d80e7e05d0ab92b',6,0),(107,X'a65a971eb71791a3de3c80887dbbe37a100a8870d66ab594eab25acc90b2858a',6,0),(108,X'960fb5898e77f51790604f705eacbde5f1a1b90a7539515906d737b62085a751',6,0),(109,X'ae305eb6f9697fbb744602086e4ca27648b6e090cff0db9602922d9dfa20381e',6,0);" ++
            "INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(100,0,X'6d6573736167655f6167656e74'),(101,0,X'726561645f7472616e736372697074'),(102,0,X'66657463685f70616765'),(103,0,X'66696e645f746f6f6c73'),(104,0,X'63616c6c2d30'),(105,0,X'63616c6c2d31'),(106,0,X'63616c6c2d32'),(107,0,X'63616c6c2d33'),(108,0,X'63616c6c2d34'),(109,0,X'63616c6c2d35');" ++
            "INSERT INTO content(content_id,digest,byte_length,private) VALUES(110,X'261cbf342cfe9ed87658daa6c6414c02739fab9be8f85bc18a3cf0b30d8e1b92',6,0);" ++
            "INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(110,0,X'63616c6c2d36');" ++
            "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,extras_content_id,part_count) VALUES" ++
            "(2,2,'brhkcj',6,3,1,X'0000000000000000000000000000000000000000000000000000000000000021',0,7,0),(2,3,'brhkcj',7,3,1,X'0000000000000000000000000000000000000000000000000000000000000022',0,7,0),(2,4,'brhkcj',8,3,1,X'0000000000000000000000000000000000000000000000000000000000000023',0,7,0),(2,5,'brhkcj',9,3,1,X'0000000000000000000000000000000000000000000000000000000000000024',0,7,0),(2,6,'brhkcj',10,3,1,X'0000000000000000000000000000000000000000000000000000000000000025',0,7,0),(2,7,'brhkcj',11,3,1,X'0000000000000000000000000000000000000000000000000000000000000026',0,7,0),(2,8,'brhkcj',12,3,1,X'0000000000000000000000000000000000000000000000000000000000000027',0,7,0);" ++
            "UPDATE session SET next_position=13 WHERE session_ref='brhkcj';" ++
            "INSERT INTO model_tool_call(operation_id,session_ref,call_ordinal,item_ordinal,name_content_id,call_id_content_id,arguments_content_id,description,field_metadata,action_kind) VALUES(2,'brhkcj',2,2,100,104,100,'Message d8mv7p',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1),(2,'brhkcj',3,3,101,105,101,'Read d8mv7p''s transcript',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1),(2,'brhkcj',4,4,101,106,101,'Read own transcript',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1),(2,'brhkcj',5,5,102,107,102,'Fetch the docs page',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1),(2,'brhkcj',6,6,102,108,102,'fetch_page',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1),(2,'brhkcj',7,7,103,109,103,'Find tools',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1),(2,'brhkcj',8,8,9,110,9,'bash',X'000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000',1);",
    } } };
}

test "the step to format 98 keeps a Bash or MCP call's saved line as its label and the Session a core call named as its subject" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const start = comptime callLines97();
            try old_store.openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            const Row = struct { ordinal: u64, label: ?[]const u8, subject: ?[]const u8 };
            const rows = [_]Row{
                .{ .ordinal = 0, .label = "Run first command", .subject = null },
                .{ .ordinal = 1, .label = "Run second command", .subject = null },
                .{ .ordinal = 2, .label = null, .subject = "d8mv7p" },
                .{ .ordinal = 3, .label = null, .subject = "d8mv7p" },
                .{ .ordinal = 4, .label = null, .subject = null },
                .{ .ordinal = 5, .label = "Fetch the docs page", .subject = null },
                .{ .ordinal = 6, .label = "fetch_page", .subject = null },
                .{ .ordinal = 7, .label = null, .subject = null },
                .{ .ordinal = 8, .label = "bash", .subject = null },
            };
            for (rows) |row| {
                const where = "operation_id=2 AND call_ordinal=?1";
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE " ++ where, .{row.ordinal}));
                if (row.label) |label| {
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE " ++ where ++ " AND call_label=?2", .{ row.ordinal, label }));
                } else {
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE " ++ where ++ " AND call_label IS NULL", .{row.ordinal}));
                }
                if (row.subject) |subject| {
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE " ++ where ++ " AND call_subject=?2", .{ row.ordinal, subject }));
                } else {
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE " ++ where ++ " AND call_subject IS NULL", .{row.ordinal}));
                }
            }
        }
    }.run);
}

fn messageLine97() old_store.Start {
    return .{ .format = 97, .sql = .{ .per_engine = .{
        .sqlite = "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(100,X'2d872b97bcf4ee4694ca276ffe13d096a379706db977b411cd9a8c0f1fa011c8',13,0,X'6d6573736167655f6167656e74'),(101,X'0d38ecfd3259949a32faa2b7729ae39148750e83cca4a0477d1499c5f439c5b5',15,0,X'726561645f7472616e736372697074'),(102,X'59bdea1dc6d57f7e3449c2e9e2d80fcc83236681969ac401ccec2e5adbb99c9e',10,0,X'66657463685f70616765'),(103,X'19def275b4f6517f179272b70ba3c7bc3fd56069c4f50b04c0b8811d1d9693dd',10,0,X'66696e645f746f6f6c73'),(104,X'504f3efb93f8334c0c667ca164d6be548cc14d583d8f04cd037eb5e8861310ab',6,0,X'63616c6c2d30'),(105,X'6eb3318760b251c70e4da6f829f65508c756e4932ac1fb77c884210f43d3274c',6,0,X'63616c6c2d31'),(106,X'9f183c02ba21bb6312bfb58c5372fc8784e96e4e3904abf11d80e7e05d0ab92b',6,0,X'63616c6c2d32'),(107,X'a65a971eb71791a3de3c80887dbbe37a100a8870d66ab594eab25acc90b2858a',6,0,X'63616c6c2d33'),(108,X'960fb5898e77f51790604f705eacbde5f1a1b90a7539515906d737b62085a751',6,0,X'63616c6c2d34'),(109,X'ae305eb6f9697fbb744602086e4ca27648b6e090cff0db9602922d9dfa20381e',6,0,X'63616c6c2d35');" ++
            "UPDATE model_tool_call SET name_content_id=100,description='Message d8mv7p',field_metadata=X'0d000000000000002d872b97bcf4ee4694ca276ffe13d096a379706db977b411cd9a8c0f1fa011c806000000000000002424a1124da95105ad0cae02f8974290bcdfa6b8f722ab0a9010a03d85dc70aa4200000000000000218db1eed2b15d82d37c2be4440ff39e46365886bd914326b0bf6fceee17f4d1' WHERE operation_id=2 AND call_ordinal=1;",
        .mysql = "INSERT INTO content(content_id,digest,byte_length,private) VALUES(100,X'2d872b97bcf4ee4694ca276ffe13d096a379706db977b411cd9a8c0f1fa011c8',13,0),(101,X'0d38ecfd3259949a32faa2b7729ae39148750e83cca4a0477d1499c5f439c5b5',15,0),(102,X'59bdea1dc6d57f7e3449c2e9e2d80fcc83236681969ac401ccec2e5adbb99c9e',10,0),(103,X'19def275b4f6517f179272b70ba3c7bc3fd56069c4f50b04c0b8811d1d9693dd',10,0),(104,X'504f3efb93f8334c0c667ca164d6be548cc14d583d8f04cd037eb5e8861310ab',6,0),(105,X'6eb3318760b251c70e4da6f829f65508c756e4932ac1fb77c884210f43d3274c',6,0),(106,X'9f183c02ba21bb6312bfb58c5372fc8784e96e4e3904abf11d80e7e05d0ab92b',6,0),(107,X'a65a971eb71791a3de3c80887dbbe37a100a8870d66ab594eab25acc90b2858a',6,0),(108,X'960fb5898e77f51790604f705eacbde5f1a1b90a7539515906d737b62085a751',6,0),(109,X'ae305eb6f9697fbb744602086e4ca27648b6e090cff0db9602922d9dfa20381e',6,0);" ++
            "INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(100,0,X'6d6573736167655f6167656e74'),(101,0,X'726561645f7472616e736372697074'),(102,0,X'66657463685f70616765'),(103,0,X'66696e645f746f6f6c73'),(104,0,X'63616c6c2d30'),(105,0,X'63616c6c2d31'),(106,0,X'63616c6c2d32'),(107,0,X'63616c6c2d33'),(108,0,X'63616c6c2d34'),(109,0,X'63616c6c2d35');" ++
            "UPDATE model_tool_call SET name_content_id=100,description='Message d8mv7p',field_metadata=X'0d000000000000002d872b97bcf4ee4694ca276ffe13d096a379706db977b411cd9a8c0f1fa011c806000000000000002424a1124da95105ad0cae02f8974290bcdfa6b8f722ab0a9010a03d85dc70aa4200000000000000218db1eed2b15d82d37c2be4440ff39e46365886bd914326b0bf6fceee17f4d1' WHERE operation_id=2 AND call_ordinal=1;",
    } } };
}

test "TPR-4 a call saved before format 98 reads its line from what the step kept, so renaming its peer changes it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const start = comptime messageLine97();
            try old_store.openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            var request: protocol.ActivityPage = .{};
            try request.session.set("brhkcj");
            try expectCallWords(&storage, request, "Message d8mv7p");
            try store_testing.exec(&storage, "UPDATE session SET label='Review the WAL' WHERE session_ref='d8mv7p'", .{});
            try expectCallWords(&storage, request, "Message Review the WAL");
        }
    }.run);
}

fn expectCallWords(storage: *Store, request: protocol.ActivityPage, second: []const u8) !void {
    const page = try store_core.activityPageForTesting(storage, request);
    var seen: [2]bool = .{ false, false };
    for (page.items[0..page.count]) |item| switch (item.value) {
        .call => |call| {
            seen[call.call_ordinal] = true;
            try std.testing.expectEqualStrings(if (call.call_ordinal == 0) "Run first command" else second, call.description.?.slice());
        },
        else => {},
    };
    try std.testing.expect(seen[0] and seen[1]);
}

const sequence_to_first_argument = "WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<?1) ";

test "a sparse backward Activity page still reaches the previous visible position" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "sparse-config");
            try submitTestMessage(&storage, &tmp, "sparse-a", "a", session.slice(), "earlier");
            try store_testing.exec(&storage, "UPDATE session_state SET next_position=next_position+100", .{});
            try submitTestMessage(&storage, &tmp, "sparse-b", "b", session.slice(), "later");
            var request: protocol.ActivityPage = .{ .direction = .backward, .limit = 1 };
            try request.session.set(session.slice());
            const page = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expect(page.more);
            request.position = page.items[0].position;
            const prior = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(1, prior.count);
            try std.testing.expect(!prior.more);
            try std.testing.expect(prior.items[0].position + 100 < request.position);
        }
    }.run);
}

test "a compaction-only Activity page skips ordinary assistant messages" {
    try store_testing.forEachEngine(struct {
        const Stats = store_testing.HistoryStats;

        fn run(engine: *store_testing.Case) !void {
            const small = try measure(engine, 10);
            const large = try measure(engine, 10_000);
            for (std.enums.values(Stats), small, large) |stats, a, b| {
                std.debug.print("work {t} {t} compaction-only {d} -> {d}\n", .{ engine.engine, stats, a, b });
                try std.testing.expect(a > 0);
                try std.testing.expectEqual(a, b);
            }
        }

        fn measure(engine: *store_testing.Case, history: usize) ![2]u64 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "ordinary-config");
            try Stats.beforeSeed(&storage);
            defer Stats.restore(&storage);
            const start = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state", .{});
            const content = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT instructions_content_id FROM head_settings session", .{});
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO admission(admission_id,session_ref,command_key,turn_id,content_id,admission_position,admitted_at,source_kind) " ++
                sequence_to_first_argument ++
                "SELECT value,?2,value+1000000,value,?4,?3+3*(value-1),1,1 FROM sequence", .{ history, session.slice(), start, content });
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,attempt_ordinal,resolution_code,resolved_at,tool_set_id,context_window) " ++
                sequence_to_first_argument ++
                "SELECT value,value,?2,1,value,?3+3*(value-1),0,1,'answer',1,(SELECT coalesce(loaded_tool_set_id,tool_set_id) FROM session_revision WHERE session_ref=?2 ORDER BY revision DESC LIMIT 1),?4 FROM sequence", .{ history, session.slice(), start, @import("../../product_defaults.zig").unlisted_context_window });
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,extras_content_id) " ++
                sequence_to_first_argument ++
                "SELECT value,0,?2,?3+3*(value-1)+1,2,?4,1,zeroblob(32),?4 FROM sequence", .{ history, session.slice(), start, content });
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at) " ++
                sequence_to_first_argument ++
                "SELECT value,?2,value,value,value,'completed',?4,?3+3*(value-1)+2,1 FROM sequence", .{ history, session.slice(), start, content });
            try store_testing.exec(&storage, "UPDATE conversation_entry SET entry_kind=3,entry_ordinal=session_position WHERE entry_kind=6 AND EXISTS(SELECT 1 FROM model_output_item i WHERE i.operation_id=conversation_entry.source_operation_id AND i.item_ordinal=conversation_entry.source_item_ordinal AND i.item_kind=2)", .{});
            try store_testing.exec(&storage, "UPDATE session_state SET next_position=next_position+3*?1", .{history});
            try store_testing.reloadIdentities(&storage);
            try std.testing.expectEqual(history, try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e JOIN model_output_item i ON i.operation_id=e.source_operation_id AND i.item_ordinal=e.source_item_ordinal WHERE e.entry_kind=3 AND i.item_kind=2", .{}));
            const request: @import("../../activity_read.zig").ActivityPage = .{ .session = session, .kinds = .initOne(.compacted) };
            var cost: [2]u64 = undefined;
            for (std.enums.values(Stats), &cost) |stats, *sample| {
                try stats.apply(&storage);
                const tables = try Stats.ActivityTables.hold(&storage, if (stats == .stale) .history else .none);
                defer tables.release();
                switch (engine.engine) {
                    .sqlite => _ = try store_core.activityPageForTesting(&storage, request),
                    .mysql => try Stats.ActivityTables.warmMetadata(&storage),
                }
                var work: store_testing.ReadWork = .{};
                try work.begin(engine, &storage);
                defer work.cancel();
                const page = try store_core.activityPageForTesting(&storage, request);
                sample.* = try work.finish();
                try std.testing.expectEqual(0, ActivityRow.count(&page));
                try std.testing.expect(!page.more);
            }
            return cost;
        }
    }.run);
}

test "an Activity page keeps its rounds and bounds its work as history grows" {
    try store_testing.forEachEngine(struct {
        const Cost = struct { rounds: [5]u16, work: [5]u64 };
        const Stats = store_testing.HistoryStats;
        const Sample = struct { stats: Stats, reopened: Stats.ActivityTables.Reopen };
        const samples = [_]Sample{
            .{ .stats = .stale, .reopened = .calls },
            .{ .stats = .stale, .reopened = .history },
            .{ .stats = .analyzed, .reopened = .none },
        };

        fn run(case: *store_testing.Case) !void {
            const small = try measure(case, 10);
            const large = try measure(case, store_testing.history_rows);
            const bound: store_testing.WorkBound = switch (case.engine) {
                .sqlite => .{ .ceiling = 140_000, .allowance = 4_000 },
                .mysql => .{ .ceiling = 10_000, .allowance = 1_500 },
            };
            for (samples, small, large) |sample, a, b| {
                try std.testing.expectEqual(a.rounds, b.rounds);
                const grouped: store_testing.WorkBound = switch (case.engine) {
                    .sqlite => .{ .ceiling = 8_000, .allowance = 2_500 },
                    .mysql => .{ .ceiling = 800, .allowance = 300 },
                };
                for (a.work, b.work, [_][]const u8{ "backward", "forward", "grouped backward", "grouped forward", "expanded" }, 0..) |before, after, direction, i| {
                    const limit = if (i == 2 or i == 3) grouped else bound;
                    try limit.check(case, sample.stats, direction, before, after);
                }
            }
        }

        fn measure(engine: *store_testing.Case, history: usize) ![samples.len]Cost {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "cost-config");
            try Stats.beforeSeed(&storage);
            defer Stats.restore(&storage);
            const start = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state", .{});
            const content = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT instructions_content_id FROM head_settings session", .{});
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO admission(admission_id,session_ref,command_key,turn_id,content_id,admission_position,admitted_at,source_kind) " ++
                sequence_to_first_argument ++
                "SELECT value,?2,value+1000000,value,?4,?3+4*(value-1),1,1 FROM sequence", .{ history, session.slice(), start, content });
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,attempt_ordinal,resolution_code,resolved_at,tool_set_id,context_window) " ++
                sequence_to_first_argument ++
                "SELECT value,value,?2,1,value,?3+4*(value-1),0,1,'tool_proposals',1,(SELECT coalesce(loaded_tool_set_id,tool_set_id) FROM session_revision WHERE session_ref=?2 ORDER BY revision DESC LIMIT 1),?4 FROM sequence", .{ history, session.slice(), start, @import("../../product_defaults.zig").unlisted_context_window });
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,attempt_ordinal,item_id_digest,extras_content_id," ++
                "call_ordinal,name_content_id,call_id_content_id,arguments_content_id,field_metadata,rejection_code,rejection_content_id,acceptance_position) " ++
                sequence_to_first_argument ++
                "SELECT value,0,?2,?3+4*(value-1)+1,3,1,zeroblob(32),?4,0,?4,?4,?4,zeroblob(120),'unknown_tool',?4,?3+4*(value-1)+2 FROM sequence", .{ history, session.slice(), start, content });
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_position,outcome_at) " ++
                sequence_to_first_argument ++
                "SELECT value,?2,value,value,value,'completed',?3+4*(value-1)+3,1 FROM sequence", .{ history, session.slice(), start });
            try store_testing.exec(&storage, "UPDATE session_state SET next_position=next_position+4*?1", .{history});
            try store_testing.reloadIdentities(&storage);
            const tail = (try store_core.readSessionForTesting(&storage, session.slice())).?.next_position;
            try submitTestMessage(&storage, &tmp, "cost-input", "input", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var identities: [20][24]u8 = undefined;
            var calls: [20]TestingCall = undefined;
            for (&calls, &identities, 0..) |*call, *identity, index| {
                const id = try std.fmt.bufPrint(identity, "cost-{d}", .{index});
                call.* = .{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "", .decoded_arguments = "" };
            }
            try settleCallsForTesting(&storage, &tmp, binding, "cost-calls", &calls);
            var stop = try completeSessionStop("cost-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);

            var cost: [samples.len]Cost = undefined;
            var opening: protocol.ActivityPage = .{ .direction = .backward };
            try opening.session.set(session.slice());
            for (samples, &cost) |setting, *sample| {
                try setting.stats.apply(&storage);
                const tables = try Stats.ActivityTables.hold(&storage, setting.reopened);
                defer tables.release();
                const warm = try store_core.activityPageForTesting(&storage, opening);
                var forward: protocol.ActivityPage = .{ .end = warm.end, .position = tail - 1 };
                try forward.session.set(session.slice());
                var grouped = opening;
                grouped.view = .grouped;
                grouped.limit = 3;
                var next = forward;
                next.view = .grouped;
                next.limit = 3;
                var expanded = forward;
                expanded.view = .expanded;
                for ([_]protocol.ActivityPage{ opening, forward, grouped, next, expanded }, 0..) |request, i| {
                    _ = try store_core.activityPageForTesting(&storage, request);
                    var work: store_testing.ReadWork = .{};
                    try work.begin(engine, &storage);
                    defer work.cancel();
                    const rounds = TwinRounds.start(&storage);
                    const page = try store_core.activityPageForTesting(&storage, request);
                    sample.rounds[i] = rounds.taken();
                    sample.work[i] = try work.finish();
                    try std.testing.expect(page.more);
                    if (request.direction == .forward) try std.testing.expectEqual(tail, page.items[0].position);
                    if (request.view == .grouped) {
                        try std.testing.expectEqual(2, page.count);
                        for (page.groups) |range| if (range) |steps| try std.testing.expectEqual(20, steps.count);
                    }
                }
            }
            return cost;
        }
    }.run);
}

test "a one-row page of a person's Messages costs the same steps after 10 or 10,000 received ones, in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try std.testing.expectEqual(try measure(case, 10), try measure(case, 10_000));
        }

        fn measure(engine: *store_testing.Case, history: usize) !u16 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "recall-config");
            const peer = try configureTestSession(&storage, "recall-peer");
            try submitTestMessage(&storage, &tmp, "recall-first", "first", session.slice(), "first");
            const start = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{session.slice()});
            const content = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT instructions_content_id FROM head_settings session WHERE session_ref=?1", .{session.slice()});
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,sender_session_ref,source_kind) " ++
                sequence_to_first_argument ++
                "SELECT 1000+value,?2,value+1000000,?4,?3+value-1,1,?5,2 FROM sequence", .{ history, session.slice(), start, content, peer.slice() });
            try store_testing.exec(&storage, "UPDATE session_state SET next_position=next_position+?1 WHERE session_ref=?2", .{ history, session.slice() });
            try store_testing.reloadIdentities(&storage);
            var request: protocol.ActivityPage = .{ .direction = .backward, .kinds = .initOne(.admission), .limit = 1 };
            try request.session.set(session.slice());
            const counter = TwinRounds.start(&storage);
            const page = try store_core.activityPageForTesting(&storage, request);
            const taken = counter.taken();
            try std.testing.expect(page.count == 1 and page.items[0].value == .admission and !page.more);
            return taken;
        }
    }.run);
}

test "a forward one-row page of a person's Messages costs the same steps past 10 or 10,000 tool groups, in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try std.testing.expectEqual(try measure(case, 10), try measure(case, 10_000));
        }

        fn measure(engine: *store_testing.Case, history: usize) !u16 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "forward-config");
            try submitTestMessage(&storage, &tmp, "forward-first", "first", session.slice(), "first");
            try submitTestMessage(&storage, &tmp, "forward-second", "second", session.slice(), "second");
            const first = try store_testing.queryU64(&storage, "SELECT min(admission_position) FROM admission", .{});
            const start = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{session.slice()});
            const content = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT instructions_content_id FROM head_settings session WHERE session_ref=?1", .{session.slice()});
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,attempt_ordinal,resolution_code,resolved_at,tool_set_id,context_window) " ++
                sequence_to_first_argument ++
                "SELECT 1000+value,1000+value,?2,1,1000+value,?3+3*(value-1),0,1,'tool_proposals',1,(SELECT coalesce(loaded_tool_set_id,tool_set_id) FROM session_revision WHERE session_ref=?2 ORDER BY revision DESC LIMIT 1),?4 FROM sequence", .{ history, session.slice(), start, @import("../../product_defaults.zig").unlisted_context_window });
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,attempt_ordinal,item_id_digest,extras_content_id," ++
                "call_ordinal,name_content_id,call_id_content_id,arguments_content_id,field_metadata,rejection_code,rejection_content_id,acceptance_position) " ++
                sequence_to_first_argument ++
                "SELECT 1000+value,0,?2,?3+3*(value-1),3,1,zeroblob(32),?4,0,?4,?4,?4,zeroblob(120),'unknown_tool',?4,?3+3*(value-1)+1 FROM sequence", .{ history, session.slice(), start, content });
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_position,outcome_at) " ++
                sequence_to_first_argument ++
                "SELECT 1000+value,?2,1000+value,1000+value,1000+value,'cancelled',?3+3*(value-1)+2,1 FROM sequence", .{ history, session.slice(), start });
            try store_testing.exec(&storage, "UPDATE session_state SET next_position=next_position+3*?1 WHERE session_ref=?2", .{ history, session.slice() });
            try store_testing.reloadIdentities(&storage);
            try submitTestMessage(&storage, &tmp, "forward-third", "third", session.slice(), "third");
            var request: protocol.ActivityPage = .{ .position = first, .kinds = .initOne(.admission), .limit = 1 };
            try request.session.set(session.slice());
            const counter = TwinRounds.start(&storage);
            const page = try store_core.activityPageForTesting(&storage, request);
            const taken = counter.taken();
            try std.testing.expect(page.count == 1 and page.items[0].position > first and page.more);
            try std.testing.expect(page.aggregates == null);
            try store_testing.exec(&storage, "UPDATE turn SET outcome_code='completed',outcome_content_id=?1 WHERE turn_id>1000", .{content});
            const end = start + history * 3 - 1;
            var folded: protocol.ActivityPage = .{ .view = .grouped, .limit = 1, .kinds = @import("../../activity_read.zig").conversation, .end = end };
            try folded.session.set(session.slice());
            for ([_]@FieldType(protocol.ActivityPage, "direction"){ .forward, .backward }) |dir| {
                folded.direction = dir;
                folded.position = if (dir == .forward) start - 1 else 0;
                var work: store_testing.ReadWork = .{};
                try work.begin(engine, &storage);
                defer work.cancel();
                const rounds = TwinRounds.start(&storage);
                const result = try store_core.activityPageForTesting(&storage, folded);
                const n = rounds.taken();
                const units = try work.finish();
                const bound: u64 = switch (engine.engine) {
                    .sqlite => 2_000 + 130 * history,
                    .mysql => 200 + 14 * history,
                };
                try std.testing.expect(n <= 20);
                try std.testing.expect(units > 0 and units <= bound);
                try std.testing.expectEqual(1, ActivityRow.count(&result));
                try std.testing.expectEqual(0, result.count);
                const range = ActivityRow.at(&result, 0).steps;
                try std.testing.expectEqual(start + 1, range.first.position);
                try std.testing.expectEqual(end - 1, range.last.position);
                try std.testing.expectEqual(history, range.count);
                try std.testing.expectEqual(dir == .backward, result.more);
            }
            return taken;
        }
    }.run);
}

test "a one-row page of a person's Messages costs the same steps past 100 or 10,000 waiting ones, in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try std.testing.expectEqual(try measure(case, 100), try measure(case, 10_000));
        }

        fn measure(engine: *store_testing.Case, history: usize) !u16 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "waiting-config");
            const start = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{session.slice()});
            const content = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT instructions_content_id FROM head_settings session WHERE session_ref=?1", .{session.slice()});
            try store_testing.withoutForeignKeys(&storage, "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,source_kind) " ++
                sequence_to_first_argument ++
                "SELECT 1000+value,?2,value+1000000,?4,?3+value-1,1,1 FROM sequence", .{ history, session.slice(), start, content });
            try store_testing.exec(&storage, "UPDATE session_state SET next_position=next_position+?1 WHERE session_ref=?2", .{ history, session.slice() });
            try store_testing.reloadIdentities(&storage);
            try submitTestMessage(&storage, &tmp, "waiting-newest", "newest", session.slice(), "newest");
            var request: protocol.ActivityPage = .{ .direction = .backward, .kinds = .initOne(.admission), .limit = 1 };
            try request.session.set(session.slice());
            const counter = TwinRounds.start(&storage);
            const page = try store_core.activityPageForTesting(&storage, request);
            const taken = counter.taken();
            try std.testing.expect(page.count == 1 and page.items[0].value.admission.state == .queued and page.more);
            try std.testing.expect(page.aggregates == null);
            return taken;
        }
    }.run);
}

test "each setting a revision changes is one session_changed row at the position it was accepted" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("change-create", "", workspace, "model-a");
            const session = (try storage.configure(&create, .{})).accepted.session;
            var request: protocol.ActivityPage = .{ .kinds = .initOne(.session_changed) };
            try request.session.set(session.slice());
            try std.testing.expectEqual(@as(usize, 0), (try store_core.activityPageForTesting(&storage, request)).count);
            try submitTestMessage(&storage, &tmp, "change-before", "change-before", session.slice(), "before");
            var change = try completeConfiguration("change-mode-label", session.slice(), workspace, "model-a");
            change.configuration.permission_mode.state = .value;
            try change.configuration.permission_mode.value.set("ask");
            change.configuration.label.state = .value;
            try change.configuration.label.value.set("renamed");
            try std.testing.expect(try storage.configure(&change, .{}) == .accepted);
            var same = try completeConfiguration("change-same", session.slice(), workspace, "model-a");
            try std.testing.expect(try storage.configure(&same, .{}) == .accepted);
            try submitTestMessage(&storage, &tmp, "change-after", "change-after", session.slice(), "after");
            const page = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 2), page.count);
            const expected = [_]protocol.SessionField{ .permission_mode, .label };
            for (page.items[0..2], expected, 0..) |item, field, ordinal| {
                try std.testing.expectEqual(page.items[0].position, item.position);
                try std.testing.expectEqual(@as(u64, ordinal), item.ordinal);
                try std.testing.expectEqual(@as(u64, 2), item.value.session_changed.revision);
                try std.testing.expectEqual(field, item.value.session_changed.field);
            }
            var all: protocol.ActivityPage = .{};
            try all.session.set(session.slice());
            const every = try store_core.activityPageForTesting(&storage, all);
            var admissions: [2]u64 = undefined;
            var seen: usize = 0;
            for (every.items[0..every.count]) |item| if (item.value == .admission) {
                admissions[seen] = item.position;
                seen += 1;
            };
            try std.testing.expectEqual(@as(usize, 2), seen);
            try std.testing.expect(admissions[0] < page.items[0].position and page.items[0].position < admissions[1]);
            request.direction = .backward;
            try expectFeedParity(&storage, session.slice());
            const backward = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 2), backward.count);
            try std.testing.expectEqual(protocol.SessionField.label, backward.items[0].value.session_changed.field);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a fresh equal instruction value records an entry, and a matching replay adds none" {
    try store_testing.forEachEngine(struct {
        const text = "Be brief.";

        fn readText(storage: *Store, session: anytype, position: u64, out: []u8) ![]const u8 {
            var reader: content_domain.ContentReader = undefined;
            reader.open(try storage.openActivityContent(&.{ .session = session, .position = position }));
            defer reader.close();
            const count = try reader.read(0, out);
            try std.testing.expectEqual(@as(usize, 0), try reader.read(count, out[count..]));
            return out[0..count];
        }

        fn countInstructionItems(storage: *Store, session: anytype) !usize {
            var request: protocol.ActivityPage = .{ .kinds = .initOne(.instruction) };
            try request.session.set(session.slice());
            var seen: usize = 0;
            while (true) {
                const page = try store_core.activityPageForTesting(storage, request);
                for (page.items[0..page.count]) |item| {
                    var buffer: [text.len]u8 = undefined;
                    try std.testing.expectEqualStrings(text, try readText(storage, session, item.position, &buffer));
                    seen += 1;
                }
                if (!page.more) break;
                request.position = page.items[page.count - 1].position;
                request.ordinal = page.items[page.count - 1].ordinal;
            }
            return seen;
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("same-instruction-create", "", workspace, "model-a");
            create.configuration.instructions = try testingBytesContent(&tmp, "same-instruction-create-text", text);
            const session = (try storage.configure(&create, .{})).accepted.session;
            const items_before = try countInstructionItems(&storage, session);
            const revision_before = (try storage.inspectSessionForTesting(session.slice())).revision;

            var update = try completeConfiguration("same-instruction-update", session.slice(), workspace, "model-a");
            update.configuration.instructions = try testingBytesContent(&tmp, "same-instruction-update-text", text);
            const accepted = try storage.configure(&update, .{});
            try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed);
            try std.testing.expectEqual(revision_before + 1, (try storage.inspectSessionForTesting(session.slice())).revision);
            const answer = [_]TestingAnswerPart{.{ .encoded = "ok", .decoded = "ok" }};
            try answerTestTurn(&storage, &tmp, session.slice(), "same-instruction-turn-0", &answer);
            try std.testing.expectEqual(items_before + 1, try countInstructionItems(&storage, session));

            const replay = try storage.configure(&update, .{});
            try std.testing.expect(replay == .accepted and replay.accepted.replayed);
            try answerTestTurn(&storage, &tmp, session.slice(), "same-instruction-turn-1", &answer);
            try std.testing.expectEqual(items_before + 1, try countInstructionItems(&storage, session));
            try std.testing.expectEqual(revision_before + 1, (try storage.inspectSessionForTesting(session.slice())).revision);
        }
    }.run);
}

test "instruction rows serve each entry that gave the model its instructions, at its own position" {
    try store_testing.forEachEngine(struct {
        const first = "Instruction text A: be brief.";
        const second = "Instruction text B: be thorough.";
        const catalog = skills_domain.Initial{ .ready = .{
            .encoded = "{\"entries\":[{\"name\":\"audit\",\"description\":\"Audit a change\",\"path\":\"/skills/audit/SKILL.md\"}]}",
            .instruction = "Available skills: audit at /skills/audit/SKILL.md",
        } };
        const Expected = struct { text: []const u8, revision: ?u64 };
        const rows = blk: {
            var table: [17]Expected = undefined;
            table[0] = .{ .text = catalog.ready.instruction.?, .revision = null };
            for (table[1..], 2..) |*row, revision| row.* = .{ .text = if (revision % 2 == 0) second else first, .revision = revision };
            break :blk table;
        };

        fn readText(storage: *Store, session: anytype, position: u64, out: []u8) ![]const u8 {
            var reader: content_domain.ContentReader = undefined;
            reader.open(try storage.openActivityContent(&.{ .session = session, .position = position }));
            defer reader.close();
            const count = try reader.read(0, out);
            try std.testing.expectEqual(@as(usize, 0), try reader.read(count, out[count..]));
            return out[0..count];
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("instruction-create", "", workspace, "model-a");
            create.configuration.instructions = .{ .state = .value, .borrowed = first.ptr, .length = first.len, .digest = protocol.contentDigest(first) };
            const session = (try storage.configureWithInitialSkills(&create, null, &catalog, .{})).accepted.session;
            const answer = [_]TestingAnswerPart{.{ .encoded = "ok", .decoded = "ok" }};
            try answerTestTurn(&storage, &tmp, session.slice(), "instruction-turn-0", &answer);
            inline for (1..17) |index| {
                const name = std.fmt.comptimePrint("instruction-turn-{d}", .{index});
                var update = try completeConfiguration(name ++ "-config", session.slice(), workspace, "model-a");
                update.configuration.instructions = try testingBytesContent(&tmp, name ++ "-text", rows[index].text);
                try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
                try answerTestTurn(&storage, &tmp, session.slice(), name, &answer);
            }

            var request: protocol.ActivityPage = .{ .kinds = .initOne(.instruction) };
            try request.session.set(session.slice());
            var seen: usize = 0;
            var pages: usize = 0;
            while (true) {
                const page = try store_core.activityPageForTesting(&storage, request);
                pages += 1;
                for (page.items[0..page.count]) |item| {
                    const expected = rows[seen];
                    const position = try store_testing.queryU64(&storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND entry_kind=2 ORDER BY session_position LIMIT 1 OFFSET ?2", .{ session.slice(), @as(u64, seen) });
                    try std.testing.expectEqual(position, item.position);
                    try std.testing.expectEqual(@as(u64, 0), item.ordinal);
                    try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT recorded_at FROM conversation_entry WHERE session_ref=?1 AND session_position=?2", .{ session.slice(), position }), item.at);
                    const turn = try store_testing.queryU64(&storage, "SELECT coalesce(turn_id,0) FROM conversation_entry WHERE session_ref=?1 AND session_position=?2", .{ session.slice(), position });
                    try std.testing.expectEqual(if (expected.revision == null) null else @as(?u64, turn), item.value.instruction.turn);
                    try std.testing.expectEqual(expected.revision, item.value.instruction.revision);
                    try std.testing.expectEqual(@as(u64, expected.text.len), item.value.instruction.content.value.text.length);
                    var buffer: [128]u8 = undefined;
                    try std.testing.expectEqualStrings(expected.text, try readText(&storage, session, position, &buffer));
                    seen += 1;
                }
                if (!page.more) break;
                request.position = page.items[page.count - 1].position;
                request.ordinal = page.items[page.count - 1].ordinal;
            }
            try std.testing.expectEqual(rows.len, seen);
            try std.testing.expectEqual(@as(usize, 2), pages);

            var all: protocol.ActivityPage = .{};
            try all.session.set(session.slice());
            var previous: ?struct { position: u64, ordinal: u64 } = null;
            var counts: [3]usize = @splat(0);
            while (true) {
                const page = try store_core.activityPageForTesting(&storage, all);
                for (page.items[0..page.count]) |item| {
                    if (previous) |before| try std.testing.expect(item.position > before.position or (item.position == before.position and item.ordinal > before.ordinal));
                    previous = .{ .position = item.position, .ordinal = item.ordinal };
                    switch (item.value) {
                        .instruction => counts[0] += 1,
                        .user => counts[1] += 1,
                        .assistant => counts[2] += 1,
                        else => {},
                    }
                }
                if (!page.more) break;
                all.position = page.items[page.count - 1].position;
                all.ordinal = page.items[page.count - 1].ordinal;
            }
            try std.testing.expectEqualSlices(usize, &.{ rows.len, 17, 17 }, &counts);

            var backward: protocol.ActivityPage = .{ .direction = .backward, .kinds = .initOne(.instruction), .limit = 1 };
            try backward.session.set(session.slice());
            const newest = try store_core.activityPageForTesting(&storage, backward);
            try std.testing.expectEqual(@as(usize, 1), newest.count);
            try std.testing.expectEqual(rows[rows.len - 1].revision, newest.items[0].value.instruction.revision);
            try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT max(session_position) FROM conversation_entry WHERE session_ref=?1 AND entry_kind=2", .{session.slice()}), newest.items[0].position);
            var others: protocol.ActivityPage = .{ .kinds = .full };
            others.kinds.remove(.instruction);
            try others.session.set(session.slice());
            while (true) {
                const page = try store_core.activityPageForTesting(&storage, others);
                for (page.items[0..page.count]) |item| try std.testing.expect(item.value != .instruction);
                if (!page.more) break;
                others.position = page.items[page.count - 1].position;
                others.ordinal = page.items[page.count - 1].ordinal;
            }

            const refused = try store_testing.queryU64(&storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND entry_kind=2 ORDER BY session_position LIMIT 1 OFFSET 3", .{session.slice()});
            try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=(SELECT content_id FROM conversation_entry WHERE session_ref=?1 AND session_position=?2)", .{ session.slice(), refused });
            try std.testing.expectError(error.SessionDamaged, storage.openActivityContent(&.{ .session = session, .position = refused }));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "skill rows serve each skill a Message bound, at its own position" {
    try store_testing.forEachEngine(struct {
        const big = blk: {
            @setEvalBranchQuota(100_000);
            var bytes: [40_000]u8 = undefined;
            for (&bytes, 0..) |*byte, index| byte.* = "abcdefghijklmnopqrstuvwxyz\n"[index % 27];
            break :blk bytes;
        };
        const turns = 9;

        fn name(comptime turn: usize, comptime ordinal: usize) []const u8 {
            return std.fmt.comptimePrint("skill-{d}-{d}", .{ turn, ordinal });
        }

        fn text(comptime turn: usize, comptime ordinal: usize) []const u8 {
            if (turn == 0 and ordinal == 2) return &big;
            return std.fmt.comptimePrint("Skill file: \"/skills/{d}/SKILL.md\"\n\nbody {d}.{d}", .{ turn, turn, ordinal });
        }

        fn readWindows(storage: *Store, session: anytype, position: u64, out: *std.ArrayList(u8)) !void {
            var reader: content_domain.ContentReader = undefined;
            reader.open(try storage.openActivityContent(&.{ .session = session, .position = position }));
            defer reader.close();
            var window: [16 * 1024]u8 = undefined;
            var at: u64 = 0;
            while (true) {
                const count = try reader.read(at, &window);
                if (count == 0) break;
                try out.appendSlice(std.testing.allocator, window[0..count]);
                at += count;
            }
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "skill-rows-config");
            inline for (0..turns) |turn| {
                const key = std.fmt.comptimePrint("skill-rows-{d}", .{turn});
                try store_testing.submitTestMessageBound(&storage, &tmp, key, key, session.slice(), "use the skills", .{ .skills = &.{
                    .{ .name = name(turn, 1), .bytes = text(turn, 1) }, .{ .name = name(turn, 2), .bytes = text(turn, 2) },
                } });
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try store_testing.settleAnswerTestTurn(&storage, &tmp, binding, key, &.{.{ .encoded = "ok", .decoded = "ok" }});
            }
            const rows = 2 * turns;

            for ([_]bool{ true, false }) |forward| {
                var request: protocol.ActivityPage = .{ .direction = if (forward) .forward else .backward, .kinds = .initOne(.skill) };
                try request.session.set(session.slice());
                var seen: usize = 0;
                var pages: usize = 0;
                while (true) {
                    const page = try store_core.activityPageForTesting(&storage, request);
                    pages += 1;
                    for (page.items[0..page.count]) |item| {
                        const index = if (forward) seen else rows - 1 - seen;
                        const turn = index / 2;
                        const ordinal = index % 2 + 1;
                        var keys: [16]u8 = undefined;
                        const command_key = try std.fmt.bufPrint(&keys, "skill-rows-{d}", .{turn});
                        const admission = try store_testing.queryU64(&storage, "SELECT admission_id FROM admission WHERE session_ref=?1 AND command_key=?2", .{ session.slice(), command_key });
                        const message_position = try store_testing.queryU64(&storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1 AND source_admission_id=?2", .{ session.slice(), admission });
                        const position = message_position + ordinal;
                        try std.testing.expectEqual(position, item.position);
                        try std.testing.expectEqual(@as(u64, 0), item.ordinal);
                        try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT recorded_at FROM conversation_entry WHERE session_ref=?1 AND session_position=?2 AND entry_kind=4", .{ session.slice(), position }), item.at);
                        const skill = item.value.skill;
                        try std.testing.expectEqual(admission, skill.admission);
                        try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT turn_id FROM admission WHERE admission_id=?1", .{admission}), skill.turn);
                        try std.testing.expectEqual(@as(u64, ordinal), skill.ordinal);
                        var expected_name: [16]u8 = undefined;
                        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_name, "skill-{d}-{d}", .{ turn, ordinal }), skill.name.slice());
                        var expected_text: [64]u8 = undefined;
                        const expected = if (turn == 0 and ordinal == 2) &big else try std.fmt.bufPrint(&expected_text, "Skill file: \"/skills/{d}/SKILL.md\"\n\nbody {d}.{d}", .{ turn, turn, ordinal });
                        try std.testing.expectEqual(@as(u64, expected.len), skill.content.value.text.length);
                        var actual: std.ArrayList(u8) = .empty;
                        defer actual.deinit(std.testing.allocator);
                        try readWindows(&storage, session, position, &actual);
                        try std.testing.expectEqualSlices(u8, expected, actual.items);
                        seen += 1;
                    }
                    if (!page.more) break;
                    request.end = page.end;
                    request.position = page.items[page.count - 1].position;
                    request.ordinal = page.items[page.count - 1].ordinal;
                }
                try std.testing.expectEqual(rows, seen);
                try std.testing.expectEqual(@as(usize, 2), pages);
            }

            var all: protocol.ActivityPage = .{};
            try all.session.set(session.slice());
            var others: protocol.ActivityPage = .{ .kinds = .full };
            others.kinds.remove(.skill);
            try others.session.set(session.slice());
            var counted: usize = 0;
            while (true) {
                const page = try store_core.activityPageForTesting(&storage, others);
                for (page.items[0..page.count]) |item| try std.testing.expect(item.value != .skill);
                if (!page.more) break;
                others.position = page.items[page.count - 1].position;
                others.ordinal = page.items[page.count - 1].ordinal;
            }
            while (true) {
                const page = try store_core.activityPageForTesting(&storage, all);
                for (page.items[0..page.count]) |item| counted += @intFromBool(item.value == .skill);
                if (!page.more) break;
                all.position = page.items[page.count - 1].position;
                all.ordinal = page.items[page.count - 1].ordinal;
            }
            try std.testing.expectEqual(rows, counted);

            const refused = try store_testing.queryU64(&storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND entry_kind=4 ORDER BY session_position LIMIT 1 OFFSET 4", .{session.slice()});
            try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=(SELECT content_id FROM conversation_entry WHERE session_ref=?1 AND session_position=?2)", .{ session.slice(), refused });
            try std.testing.expectError(error.SessionDamaged, storage.openActivityContent(&.{ .session = session, .position = refused }));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "every kind of Conversation entry a model is given has an Activity row at its position" {
    try store_testing.forEachEngine(struct {
        fn serving(kind: HistoricalEntryKind) []const protocol.ActivityItem.Kind {
            return switch (kind) {
                .user => &.{.user},
                .instruction => &.{.instruction},
                .skill => &.{.skill},
                .agents_md => &.{.agents_md},
                .provider_output => &.{ .assistant, .call, .hosted_call, .compacted },
                .tool_results => &.{.tool_result},
                .operation => &.{.model_call},
            };
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const first = "Instruction text A.";
            const second = "Instruction text B.";
            var create = try completeConfiguration("complete-create", "", workspace, "model-a");
            create.configuration.instructions = .{ .state = .value, .borrowed = first.ptr, .length = first.len, .digest = protocol.contentDigest(first) };
            const session = (try storage.configure(&create, .{})).accepted.session;
            try answerTestTurn(&storage, &tmp, session.slice(), "complete-first", &.{.{ .encoded = "ok", .decoded = "ok" }});
            var update = try completeConfiguration("complete-update", session.slice(), workspace, "model-a");
            update.configuration.instructions = try testingBytesContent(&tmp, "complete-update-text", second);
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try store_testing.submitTestMessageBound(&storage, &tmp, "complete-input", "complete-input", session.slice(), "propose", .{
                .skills = &.{ .{ .name = "complete-a", .bytes = "skill text a" }, .{ .name = "complete-b", .bytes = "skill text b" } },
                .agents_md = &.{.{ .directory = "/complete", .text = "# AGENTS.md instructions for /complete\n\n<INSTRUCTIONS>\nagents text\n</INSTRUCTIONS>" }},
            });
            const calling = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, calling, "complete-calls");
            var stop = try completeSessionStop("complete-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try submitTestMessage(&storage, &tmp, "complete-next", "complete-next", session.slice(), "continue");
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;

            const Row = struct { position: u64, kind: protocol.ActivityItem.Kind };
            var rows: std.ArrayList(Row) = .empty;
            defer rows.deinit(std.testing.allocator);
            var request: protocol.ActivityPage = .{ .kinds = .full };
            try request.session.set(session.slice());
            while (true) {
                const page = try store_core.activityPageForTesting(&storage, request);
                for (page.items[0..page.count]) |item| try rows.append(std.testing.allocator, .{ .position = item.position, .kind = std.meta.activeTag(item.value) });
                if (!page.more) break;
                request.position = page.items[page.count - 1].position;
                request.ordinal = page.items[page.count - 1].ordinal;
            }

            var view: TestingPage = undefined;
            view.open(&storage, next);
            defer view.close();
            var given: std.EnumSet(HistoricalEntryKind) = .empty;
            var after: u64 = 0;
            while (try view.nextEntry(after)) |entry| {
                after = entry.position;
                given.insert(entry.kind);
                if (entry.kind == .tool_results) while (try view.nextToolResult()) |_| {};
                const kinds = serving(entry.kind);
                const served = for (rows.items) |row| {
                    if (row.position == entry.position and std.mem.indexOfScalar(protocol.ActivityItem.Kind, kinds, row.kind) != null) break true;
                } else false;
                if (!served) std.debug.print("no Activity row serves the {s} entry at position {d}\n", .{ @tagName(entry.kind), entry.position });
                try std.testing.expect(served);
            }
            try std.testing.expectEqual(std.EnumSet(HistoricalEntryKind).full, given);
        }
    }.run);
}

test "call and forwarded approval rows expose saved identity description and original arguments" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var digests: [membership_records.len][32]u8 = undefined;
            const host_tool_set = membershipToolSet(&digests);
            for ([_][]const u8{ "fetch_page", "bash", "start_agent" }) |tool| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
                defer storage.close() catch unreachable;
                const parent = try configureTestSession(&storage, "inline-parent");
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                var configure = try completeConfiguration("inline-child", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
                configure.configuration.tools = try .of(&.{tool});
                configure.configuration.permission_mode.state = .value;
                try configure.configuration.permission_mode.value.set("ask");
                const child = (try storage.configure(&configure, .{})).accepted.session;
                try store_testing.attach(&storage, parent.slice(), child.slice());
                try submitTestMessage(&storage, &tmp, "inline-input", "inline-message", child.slice(), "call");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const mcp = std.mem.eql(u8, tool, "fetch_page");
                const bash = std.mem.eql(u8, tool, "bash");
                if (mcp) {
                    const last_ordinal: u64 = @import("../../tool_name.zig").max_tools - 1;
                    const frozen_mcp_member = " WHERE tool_set_id=(SELECT tool_set_id FROM model_call WHERE operation_id=?1) " ++
                        "AND tool_record_id IN (SELECT tool_record_id FROM tool_record WHERE name=?2 AND owner='mcp')";
                    try store_testing.exec(&storage, "UPDATE tool_set_member SET ordinal=?3" ++ frozen_mcp_member, .{ model.operation_id, tool, last_ordinal });
                    try std.testing.expectEqual(last_ordinal, try store_testing.queryU64(&storage, "SELECT ordinal FROM tool_set_member" ++ frozen_mcp_member, .{ model.operation_id, tool }));
                    var update: @TypeOf(configure) = .{};
                    try update.key.set("inline-remove-mcp");
                    update.session = child;
                    update.configuration.tools = try .of(&.{"bash"});
                    try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
                }
                const arguments = if (mcp) "{ \"rui_call_description\": \"Fetch inline\", \"url\": \"https://example.test\" }" else if (bash) "{ \"description\": \"Print inline\", \"cmd\": \"printf inline\", \"timeout_ms\": null }" else "{ \"task\": \"child task\" }";
                const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments, .{});
                defer std.testing.allocator.free(encoded);
                try settleCallsForTesting(&storage, &tmp, model, "inline-call", &.{.{ .item_id = "inline-item", .name = tool, .encoded_call_id = "inline-id", .decoded_call_id = "inline-id", .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = arguments }});
                const own = try store_core.activityPageForTesting(&storage, .{ .session = child, .kinds = .initMany(&.{ .call, .approval_requested }) });
                const call = own.items[0].value.call;
                try std.testing.expectEqualStrings(tool, call.tool.?.slice());
                if (mcp or bash) {
                    try std.testing.expect(call.description != null);
                    try std.testing.expectEqualStrings(if (mcp) "Fetch inline" else "Print inline", call.description.?.slice());
                }
                if (mcp) try std.testing.expectEqualStrings("docs", call.server.?.slice()) else try std.testing.expect(call.server == null);
                try expectActivityArguments(&storage, child, own.items[0], arguments);
                try std.testing.expectEqual(@as(usize, if (mcp or bash) 2 else 1), own.count);
                if (mcp or bash) {
                    const approval = own.items[1].value.approval_requested;
                    try std.testing.expectEqualDeep(call.description, approval.description);
                    try std.testing.expectEqualDeep(call.tool, approval.tool);
                    try std.testing.expectEqualDeep(call.server, approval.server);
                    try expectActivityArguments(&storage, child, own.items[1], arguments);
                    try store_testing.drainPeerMail(&storage);
                    const forwarded = try store_core.activityPageForTesting(&storage, .{ .session = parent, .kinds = .initOne(.approval_requested) });
                    try std.testing.expectEqual(@as(usize, 1), forwarded.count);
                    try store_testing.expectApproval(approval, forwarded.items[0].value.approval_requested);
                    try expectActivityArguments(&storage, parent, forwarded.items[0], arguments);
                }
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "Activity full page keeps call approval and model decoder scratch disjoint" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var digests: [membership_records.len][32]u8 = undefined;
            const host_tool_set = membershipToolSet(&digests);
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
            defer storage.close() catch unreachable;
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var configure = try completeConfiguration("scratch-config", "", try canonicalCwd(std.testing.io, &workspace), "model-a");
            configure.configuration.tools = try .of(&.{ "bash", "fetch_page" });
            configure.configuration.permission_mode.state = .value;
            try configure.configuration.permission_mode.value.set("ask");
            const session = (try storage.configure(&configure, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "scratch-first", "scratch-first-message", session.slice(), "first");
            try answerTestTurn(&storage, &tmp, session.slice(), "scratch-answer", &.{.{ .encoded = "done", .decoded = "done" }});
            try submitTestMessage(&storage, &tmp, "scratch-next", "scratch-next-message", session.slice(), "next");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const allocator = arena.allocator();
            var calls: [protocol.ActivityPage.items / 2]TestingCall = undefined;
            var descriptions: [calls.len][]const u8 = undefined;
            for (&calls, &descriptions, 0..) |*call, *description, i| {
                const bytes = try allocator.alloc(u8, 1 + i * @as(usize, if (i % 2 == 0) 28 else 12));
                @memset(bytes, @as(u8, @intCast('a' + i)));
                description.* = bytes;
                const mcp = i % 2 == 0;
                const arguments = try std.fmt.allocPrint(allocator, "{{\"{s}\":\"{s}\",\"cmd\":\"true\"}}", .{ if (mcp) "rui_call_description" else "description", bytes });
                const encoded = try std.json.Stringify.valueAlloc(allocator, arguments, .{});
                const id = try std.fmt.allocPrint(allocator, "scratch-{d}", .{i});
                call.* = .{ .item_id = id, .name = if (mcp) "fetch_page" else "bash", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = arguments };
            }
            try settleCallsForTesting(&storage, &tmp, model, "scratch-calls", &calls);
            var request: protocol.ActivityPage = .{ .session = session, .kinds = .initMany(&.{ .call, .approval_requested }) };
            const full = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, protocol.ActivityPage.items), full.count);
            try std.testing.expect(!full.more);
            for (full.items[0..full.count]) |item| try check(&storage, session, item, &calls, &descriptions);
            request.kinds.insert(.model_call);
            inline for (.{ .forward, .backward }) |direction| {
                request.direction = direction;
                request.position = 0;
                request.ordinal = null;
                var count: usize = 0;
                var models: usize = 0;
                var answered = false;
                var proposed = false;
                while (true) {
                    const page = try store_core.activityPageForTesting(&storage, request);
                    for (page.items[0..page.count]) |item| {
                        count += 1;
                        if (item.value == .model_call) {
                            const decoded = item.value.model_call;
                            try std.testing.expectEqualStrings("model-a", decoded.model.slice());
                            try std.testing.expectEqual(@as(u64, 1), decoded.attempts);
                            if (std.mem.eql(u8, decoded.status.slice(), "answer")) {
                                try std.testing.expect(!answered);
                                answered = true;
                            } else {
                                try std.testing.expectEqualStrings("tool_proposals", decoded.status.slice());
                                try std.testing.expect(!proposed);
                                proposed = true;
                            }
                            models += 1;
                        } else try check(&storage, session, item, &calls, &descriptions);
                    }
                    if (!page.more) break;
                    const edge = page.items[page.count - 1];
                    request.position = edge.position;
                    request.ordinal = edge.ordinal;
                }
                try std.testing.expectEqual(@as(usize, calls.len * 2 + 2), count);
                try std.testing.expectEqual(@as(usize, 2), models);
            }
            try std.testing.expect(!storage.isFenced());
        }

        fn check(storage: *Store, session: protocol.Bounded(protocol.max_session_bytes), item: protocol.ActivityItem, calls: []const TestingCall, descriptions: []const []const u8) !void {
            const ordinal = switch (item.value) {
                .call => |call| call.call_ordinal,
                .approval_requested => |approval| approval.call_ordinal,
                else => return error.UnexpectedActivityKind,
            };
            const description, const tool, const server = switch (item.value) {
                .call => |call| .{ call.description, call.tool, call.server },
                .approval_requested => |approval| .{ approval.description, approval.tool, approval.server },
                else => unreachable,
            };
            try std.testing.expectEqualStrings(descriptions[ordinal], description.?.slice());
            try std.testing.expectEqualStrings(calls[ordinal].name, tool.?.slice());
            if (ordinal % 2 == 0) try std.testing.expectEqualStrings("docs", server.?.slice()) else try std.testing.expect(server == null);
            try expectActivityArguments(storage, session, item, calls[ordinal].decoded_arguments);
        }
    }.run);
}

test "each readable reasoning part is its own row in operation order, encrypted reasoning has none, and deleted text reads unavailable" {
    try store_testing.forEachEngine(struct {
        fn readText(storage: *Store, session: anytype, item: protocol.ActivityItem, out: []u8) ![]const u8 {
            var reader: content_domain.ContentReader = undefined;
            reader.open(try storage.openActivityContent(&.{ .session = session, .position = item.position, .ordinal = item.ordinal }));
            defer reader.close();
            return out[0..try reader.read(0, out)];
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "reasoning-rows");
            try submitTestMessage(&storage, &tmp, "reasoning-rows-input", "reasoning-rows-input", session.slice(), "question");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const items = [_][]const u8{
                "{\"type\":\"reasoning\",\"id\":\"r0\",\"summary\":[],\"encrypted_content\":\"sealed\"}",
                "{\"type\":\"reasoning\",\"id\":\"r1\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"first\"},{\"type\":\"summary_text\",\"text\":\"second\"}],\"content\":[{\"type\":\"reasoning_text\",\"text\":\"deep\"}],\"encrypted_content\":\"opaque\"}",
                "{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}",
            };
            try settleItemsForTesting(&storage, &tmp, binding, &items, "answer");
            var request: protocol.ActivityPage = .{ .kinds = .initOne(.reasoning) };
            try request.session.set(session.slice());
            const page = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 3), page.count);
            const parts = [_]protocol.ActivityItem.ReasoningPart{ .summary, .summary, .text };
            const texts = [_][]const u8{ "first", "second", "deep" };
            for (0..page.count) |index| {
                const item = page.items[index];
                try std.testing.expectEqual(page.items[0].position, item.position);
                try std.testing.expectEqual(@as(u64, index), item.ordinal);
                try std.testing.expectEqual(binding.operation_id, item.value.reasoning.operation);
                try std.testing.expectEqual(parts[index], item.value.reasoning.part);
                const identity = item.value.reasoning.content.value.identity();
                try std.testing.expectEqual(@as(u64, texts[index].len), identity.length);
                try std.testing.expectEqualSlices(u8, &protocol.contentDigest(texts[index]), &identity.digest);
                var buffer: [16]u8 = undefined;
                try std.testing.expectEqualStrings(texts[index], try readText(&storage, session, item, &buffer));
            }
            var everything: protocol.ActivityPage = .{ .kinds = .full };
            try everything.session.set(session.slice());
            const all = try store_core.activityPageForTesting(&storage, everything);
            var reasoning: usize = 0;
            for (all.items[0..all.count]) |item| reasoning += @intFromBool(item.value == .reasoning);
            try std.testing.expectEqual(@as(usize, 3), reasoning);

            const deep_digest = protocol.contentDigest("deep");
            const deep = store_testing.Blob{ .bytes = &deep_digest };
            try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE digest=?1", .{deep});
            try std.testing.expectEqual(@as(usize, 2), (try store_core.activityPageForTesting(&storage, request)).count);
            try store_testing.exec(&storage, "UPDATE content SET private=0 WHERE digest=?1", .{deep});

            for (texts) |text| try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE digest=?1", .{store_testing.Blob{ .bytes = &protocol.contentDigest(text) }});
            const gone = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 3), gone.count);
            for (gone.items[0..gone.count]) |item| try std.testing.expect(item.value.reasoning.content == .unavailable);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "reasoning cursors cross sparse and private packed pages in both directions" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const parts = @import("../../packed_parts.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "packed-reasoning");
            try submitTestMessage(&storage, &tmp, "packed-input", "packed-input", session.slice(), "question");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleItemsForTesting(&storage, &tmp, binding, &.{
                \\{"type":"reasoning","id":"r1","summary":[{"type":"summary_text","text":"shown"},{"type":"summary_text","text":"hidden"}],"encrypted_content":"opaque"}
                ,
                \\{"type":"message","id":"m0","role":"assistant","content":[{"type":"output_text","text":"answer"}]}
                ,
            }, "answer");
            const position = try store_testing.queryU64(&storage, "SELECT session_position FROM model_output_item WHERE item_kind=1", .{});
            const shown = try store_testing.queryU64(&storage, "SELECT content_id FROM content WHERE digest=?1", .{store_testing.Blob{ .bytes = &protocol.contentDigest("shown") }});
            const hidden = try store_testing.queryU64(&storage, "SELECT content_id FROM content WHERE digest=?1", .{store_testing.Blob{ .bytes = &protocol.contentDigest("hidden") }});
            try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{hidden});
            const visible = [_]u64{ 0, 31, 32, 63, 64, 704 };
            for (0..23) |index| {
                var buffer: [parts.max_bytes]u8 = undefined;
                var page: [parts.capacity]parts.Part = undefined;
                var count: usize = 0;
                for (0..parts.capacity) |offset| {
                    const ordinal = index * parts.capacity + offset;
                    if (ordinal == 1) continue;
                    page[count] = .{ .ordinal = ordinal, .array = 2, .kind = 3, .text_content_id = if (std.mem.indexOfScalar(u64, &visible, ordinal) != null) shown else hidden, .extras_content_id = shown };
                    if (ordinal == 2) page[count] = .{ .ordinal = ordinal, .array = 2, .kind = 0, .extras_content_id = shown };
                    count += 1;
                }
                const bytes = try parts.encode(index, page[0..count], &buffer);
                if (index == 0) {
                    try store_testing.exec(&storage, "UPDATE conversation_entry SET item_parts=?1 WHERE source_operation_id=?2 AND source_item_ordinal=0", .{ bytes, binding.operation_id });
                } else try store_testing.exec(&storage, "INSERT INTO model_output_page(operation_id,item_ordinal,first_ordinal,item_parts) VALUES(?1,0,?2,?3)", .{ binding.operation_id, index * parts.capacity, bytes });
            }
            var request: protocol.ActivityPage = .{ .kinds = .initOne(.reasoning), .limit = 2 };
            try request.session.set(session.slice());
            for ([_]bool{ true, false }) |forward| {
                request.direction = if (forward) .forward else .backward;
                request.position = 0;
                request.ordinal = null;
                var seen: usize = 0;
                while (seen < visible.len) {
                    const page = try store_core.activityPageForTesting(&storage, request);
                    try std.testing.expectEqual(@as(usize, 2), page.count);
                    for (page.items[0..page.count]) |item| {
                        try std.testing.expectEqual(position, item.position);
                        try std.testing.expectEqual(visible[if (forward) seen else visible.len - seen - 1], item.ordinal);
                        seen += 1;
                        request.position = item.position;
                        request.ordinal = item.ordinal;
                    }
                    try std.testing.expectEqual(seen < visible.len, page.more);
                }
            }
            try store_testing.exec(&storage, "INSERT INTO model_output_page(operation_id,item_ordinal,first_ordinal,item_parts) SELECT source_operation_id,source_item_ordinal,0,item_parts FROM conversation_entry WHERE source_operation_id=?1 AND source_item_ordinal=0", .{binding.operation_id});
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM conversation_entry WHERE source_operation_id=?1 AND source_item_ordinal=0", .{binding.operation_id});
            request.ordinal = 32;
            const orphan = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 2), orphan.count);
            try std.testing.expectEqual(@as(u64, 31), orphan.items[0].ordinal);
            try std.testing.expectEqual(@as(u64, 0), orphan.items[1].ordinal);
            try std.testing.expect(!orphan.more);
            request.direction = .forward;
            request.kinds.insert(.assistant);
            request.ordinal = 64;
            const mixed = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 2), mixed.count);
            try std.testing.expectEqual(@as(u64, 704), mixed.items[0].ordinal);
            try std.testing.expect(mixed.items[1].value == .assistant);
            try std.testing.expect(!mixed.more);
            request.kinds = .initOne(.assistant);
            for ([_]u64{ 1, 2, 3, 100, 705, 999 }) |ordinal| {
                request.ordinal = ordinal;
                try std.testing.expectError(error.InvalidCursor, store_core.activityPageForTesting(&storage, request));
                try std.testing.expectError(error.ContentNotFound, storage.openActivityContent(&.{ .session = session, .position = position, .ordinal = ordinal }));
            }
            var reader: content_domain.ContentReader = undefined;
            reader.open(try storage.openActivityContent(&.{ .session = session, .position = position, .ordinal = 704 }));
            defer reader.close();
            var text: [8]u8 = undefined;
            try std.testing.expectEqualStrings("shown", text[0..try reader.read(0, &text)]);
        }
    }.run);
}

test "approval mail binds the parent decision across reopen and relay" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const root = try configureTestSession(&storage, "approval-root");
            const parent = try configureTestSession(&storage, "approval-parent");
            const child = try configureTestSessionAsk(&storage, "approval-child");
            try store_testing.attach(&storage, root.slice(), parent.slice());
            try store_testing.attach(&storage, parent.slice(), child.slice());
            try submitTestMessage(&storage, &tmp, "approval-input", "approval-input", child.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.drainPeerMail(&storage);
            try settleTwoActionsForTesting(&storage, &tmp, binding, "approval-actions");
            var driver: @import("mail.zig").Driver = .{ .storage = &storage };
            defer driver.deinit();
            var tree: @import("../domain/tree_mail.zig").Hook = .{};
            try std.testing.expectEqual(1, try driver.discover());
            try std.testing.expectError(error.InjectedCommitFailure, driver.deliver(&tree, false, .{ .before_commit = true }));
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_inbox", .{}));
            try std.testing.expectEqual(2, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE kind='approval' AND delivered IS NULL", .{}));
            try std.testing.expectEqual(1, try driver.deliver(&tree, true, .{}));
            const placed = try store_core.activityPageForTesting(&storage, .{ .session = parent, .kinds = .initOne(.approval_requested) });
            try std.testing.expectEqual(1, placed.count);
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
            var deny: protocol.PermissionDecisionCommand = .{ .session = parent, .action_id = placed.items[0].value.approval_requested.action };
            try deny.key.set("approval-before-ack");
            try std.testing.expect(storage.decidePermission(&deny, .{}) == .accepted);
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expect(storage.decidePermission(&deny, .{}).accepted.replayed);
            try store_testing.drainPeerMail(&storage);
            deny.session = root;
            try std.testing.expect(storage.decidePermission(&deny, .{}) == .conflict);
            try deny.key.set("approval-after-relay");
            try std.testing.expectEqual(.action_not_pending, storage.decidePermission(&deny, .{}).rejected.code);
            try std.testing.expectEqual(4, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE kind='approval' AND frame_content_id IS NOT NULL", .{}));
        }
    }.run);
}

noinline fn expectFeedParity(storage: *Store, session: []const u8) !void {
    const facts = @import("../../activity_facts.zig");
    const Expected = struct { key: facts.Search.Cursor, at: u64, kind: facts.Item.Kind, step: bool };
    var request: protocol.ActivityPage = .{ .kinds = @import("../../activity_read.zig").conversation };
    try request.session.set(session);
    for ([_]@FieldType(protocol.ActivityPage, "direction"){ .forward, .backward }) |direction| {
        request.direction = direction;
        request.view = .raw;
        const raw = try store_core.activityPageForTesting(storage, request);
        try std.testing.expect(!raw.more);
        var expected: [protocol.ActivityPage.items]Expected = undefined;
        var len: usize = 0;
        for (raw.items[0..raw.count]) |*item| {
            const role = activity_window.FeedRole.of(&item.value);
            if (role == .hidden) continue;
            expected[len] = .{ .key = .{ .position = item.position, .ordinal = item.ordinal }, .at = item.at, .kind = item.value, .step = role == .step };
            len += 1;
        }
        for ([_]protocol.ActivityPage.View{ .expanded, .grouped }) |view| {
            request.view = view;
            const page = try store_core.activityPageForTesting(storage, request);
            try std.testing.expect(!page.more);
            var i: usize = 0;
            for (0..ActivityRow.count(&page)) |row_index| {
                try std.testing.expect(i < len);
                const row = ActivityRow.at(&page, row_index);
                const start = i;
                i += 1;
                if (view == .grouped and expected[start].step) {
                    while (i < len and expected[i].step) i += 1;
                }
                if (i == start + 1) {
                    try std.testing.expect(row == .item);
                    try std.testing.expectEqual(expected[start].key, row.boundary(direction));
                    try std.testing.expectEqual(expected[start].kind, std.meta.activeTag(row.item.value));
                    try std.testing.expectEqual(expected[start].at, row.item.at);
                } else {
                    const first = expected[if (direction == .forward) start else i - 1];
                    const last = expected[if (direction == .forward) i - 1 else start];
                    try std.testing.expect(row == .steps);
                    try std.testing.expectEqual(facts.StepRange{ .first = first.key, .last = last.key, .first_at = first.at, .last_at = last.at, .count = i - start }, row.steps);
                }
            }
            try std.testing.expectEqual(len, i);
        }
    }
}

test "grouped Activity matches the raw feed across delivered messages, peer admissions and settings" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const sender = try shared_fixtures.configurePeerSender(&storage, "sender");
            const receiver = try configureTestSession(&storage, "receiver");
            var cwd: [protocol.max_workspace_bytes]u8 = undefined;
            var change = try completeConfiguration("switch", receiver.slice(), try canonicalCwd(std.testing.io, &cwd), "model-a");
            try change.configuration.provider.value.set("openai");
            change.configuration.label.state = .value;
            try change.configuration.label.value.set("renamed");
            try std.testing.expect(try storage.configure(&change, .{}) == .accepted);
            const target = receiver.slice();
            const first = try shared_fixtures.proposeMessageAgentCalls(&storage, &tmp, sender.slice(), &.{ .{ .id = target, .text = "first" }, .{ .id = target, .text = "second" } });
            try std.testing.expect(try store_testing.sendMessage(&storage, first, target, null));
            const next = try shared_fixtures.nextMessageAgent(&storage);
            try std.testing.expect(try store_testing.sendMessage(&storage, next, target, null));
            inline for (.{ "peer-one", "peer-two" }) |name| {
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try store_testing.settleAnswerTestTurn(&storage, &tmp, binding, name, &.{.{ .encoded = "ok", .decoded = "ok" }});
            }
            try expectFeedParity(&storage, sender.slice());
            try expectFeedParity(&storage, target);
        }
    }.run);
}

test "grouped Activity applies child endings between steps before limiting either direction" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |completed| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const root = try configureTestSession(&storage, "root");
                const parent = try configureTestSession(&storage, "parent");
                const child = try configureTestSession(&storage, "child");
                try store_testing.attach(&storage, root.slice(), parent.slice());
                try store_testing.attach(&storage, parent.slice(), child.slice());
                try submitTestMessage(&storage, &tmp, "child-task", "child-task", child.slice(), "answer");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const sender = try shared_fixtures.configurePeerSender(&storage, "sender");
                const target = root.slice();
                const first = try shared_fixtures.proposeMessageAgentCalls(&storage, &tmp, sender.slice(), &.{ .{ .id = target, .text = "before" }, .{ .id = target, .text = "after" } });
                try std.testing.expect(try store_testing.sendMessage(&storage, first, target, null));
                if (completed) {
                    try store_testing.settleAnswerTestTurn(&storage, &tmp, binding, "answer", &.{.{ .encoded = "ok", .decoded = "ok" }});
                } else {
                    try storage.settleModelAttemptFailure(binding, .{ .uncorrelated = "provider_failure" }, .ordinary, .{});
                }
                try std.testing.expect(try store_testing.deliverChildEnding(&storage, binding.turn_id, .{}));
                const next = try shared_fixtures.nextMessageAgent(&storage);
                try std.testing.expect(try store_testing.sendMessage(&storage, next, target, null));
                const raw = try store_core.activityPageForTesting(&storage, .{ .session = root, .kinds = .initOne(.turn_ended) });
                try std.testing.expectEqual(1, raw.count);
                try std.testing.expectEqual(completed, raw.items[0].value.turn_ended.ending.sign() == .finished);
                const start = try store_testing.queryU64(&storage, "SELECT min(admission_position) FROM admission WHERE session_ref=?1", .{target});
                for ([_]@FieldType(protocol.ActivityPage, "direction"){ .forward, .backward }) |direction| {
                    const page = try store_core.activityPageForTesting(&storage, .{
                        .session = root,
                        .view = .grouped,
                        .direction = direction,
                        .position = if (direction == .forward) start - 1 else 0,
                        .limit = 1,
                    });
                    try std.testing.expectEqual(1, ActivityRow.count(&page));
                    if (completed) {
                        try std.testing.expectEqual(2, ActivityRow.at(&page, 0).steps.count);
                    } else {
                        try std.testing.expect(page.more and ActivityRow.at(&page, 0) == .item);
                    }
                }
                try expectFeedParity(&storage, target);
                try store_testing.exec(&storage, "UPDATE session_inbox SET frame_content_id=NULL WHERE target_ref=?1 AND kind='ending'", .{target});
                try expectFeedParity(&storage, target);
            }
        }
    }.run);
}

test "grouped Activity returns one range per run and reads its details in either direction" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "range-config");
            try submitTestMessage(&storage, &tmp, "range-input", "range-input", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, binding, "range-calls");
            var stop = try completeSessionStop("range-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            const publication = try store_testing.queryU64(&storage, "SELECT max(acceptance_position) FROM action_operation", .{});
            try store_testing.exec(&storage, "UPDATE action_operation SET resolved_at=CASE WHEN acceptance_position=?1 THEN 100 ELSE 200 END", .{publication});
            try expectFeedParity(&storage, session.slice());
            for ([_]@FieldType(protocol.ActivityPage, "direction"){ .forward, .backward }) |direction| {
                var request: protocol.ActivityPage = .{ .view = .grouped, .direction = direction, .limit = 1 };
                try request.session.set(session.slice());
                var seen: usize = 0;
                var saw_stop = false;
                var saw_input = false;
                for (0..12) |_| {
                    const page = try store_core.activityPageForTesting(&storage, request);
                    try std.testing.expectEqual(1, ActivityRow.count(&page));
                    const row = ActivityRow.at(&page, 0);
                    switch (row) {
                        .steps => |steps| {
                            try std.testing.expectEqual(0, page.count);
                            try std.testing.expectEqual(2, steps.count);
                            try std.testing.expectEqual(publication, steps.first.position);
                            try std.testing.expectEqual(publication, steps.last.position);
                            try std.testing.expectEqual(1, steps.first.ordinal);
                            try std.testing.expectEqual(2, steps.last.ordinal);
                            try std.testing.expectEqual(100, steps.first_at);
                            try std.testing.expectEqual(100, steps.last_at);
                            var open = request;
                            open.view = .expanded;
                            for (0..2) |index| {
                                const detail = try store_core.activityPageForTesting(&storage, open);
                                try std.testing.expectEqual(1, detail.count);
                                const item = detail.items[0];
                                try std.testing.expect(item.value == .tool_result);
                                try std.testing.expectEqual(publication, item.position);
                                try std.testing.expectEqual(if (direction == .forward) index + 1 else 2 - index, item.ordinal);
                                open.position = item.position;
                                open.ordinal = item.ordinal;
                            }
                            seen += 1;
                        },
                        .item => |item| switch (item.value) {
                            .stop => saw_stop = true,
                            .user => saw_input = true,
                            .admission, .turn_ended => {},
                            else => return error.UnexpectedRow,
                        },
                    }
                    if (!page.more) break;
                    const next = row.boundary(direction);
                    request.end = page.end;
                    request.position = next.position;
                    request.ordinal = next.ordinal;
                } else return error.NoProgress;
                try std.testing.expect(saw_input and saw_stop);
                try std.testing.expectEqual(1, seen);
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "grouped Activity checks a batch closed by a background Action at its original publication" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionWithMode(&storage, "background-owner", "bypass");
            const action = try shared_fixtures.proposeBash(&storage, &tmp, session.slice(), "{\"description\":\"Held tool\",\"cmd\":\"true\"}");
            var command: @import("../../command_input.zig").ActionBackgroundCommand = .{ .action_id = action };
            try command.session.set(session.slice());
            try command.key.set("publish-background");
            try std.testing.expect(storage.backgroundAction(.{ .command = &command }, .{}) == .accepted);
            try expectFeedParity(&storage, session.slice());
            const publication = try store_testing.queryU64(&storage, "SELECT background_position FROM action_operation WHERE action_id=?1", .{action});
            var request: protocol.ActivityPage = .{ .position = publication, .ordinal = 1, .view = .grouped, .end = publication };
            try request.session.set(session.slice());
            try std.testing.expectEqual(0, ActivityRow.count(&try store_core.activityPageForTesting(&storage, request)));
        }
    }.run);
}

test "Activity rejects a publication pointing to an earlier operation in the same Session" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "owner-config");
            try submitTestMessage(&storage, &tmp, "owner-input", "input", session.slice(), "propose");
            const ids = [_][]const u8{ "one", "two", "three", "four", "five" };
            var calls: [ids.len]TestingCall = undefined;
            for (&calls, ids) |*call, id| call.* = .{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "", .decoded_arguments = "" };
            const position = "SELECT session_position FROM conversation_entry WHERE entry_kind=7 AND source_operation_id=?1";
            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, first, "owner-a", calls[0..2]);
            const second = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, second, "owner-b", calls[2..3]);
            const third = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, third, "owner-c", calls[3..]);
            const before = try store_testing.queryU64(&storage, position, .{first.operation_id});
            const publication = try store_testing.queryU64(&storage, position, .{second.operation_id});
            const after = try store_testing.queryU64(&storage, position, .{third.operation_id});
            const conversation = @import("../../activity_read.zig").conversation;
            const exact: protocol.ReadActivityContent = .{ .session = session, .position = publication, .ordinal = 1 };
            for ([_]bool{ false, true }) |damaged| {
                if (damaged) {
                    try store_testing.exec(&storage, "UPDATE conversation_entry SET source_operation_id=?1 WHERE entry_kind=7 AND session_position=?2", .{ first.operation_id, publication });
                    try std.testing.expectError(error.SessionDamaged, storage.openActivityContent(&exact));
                    try std.testing.expectError(error.SessionDamaged, storage.activityTool(&exact));
                } else {
                    _ = try storage.openActivityContent(&exact);
                    _ = try storage.activityTool(&exact);
                }
                for (std.enums.values(protocol.ActivityPage.View)) |view| {
                    for (std.enums.values(activity_window.Window.Direction)) |direction| {
                        var request: protocol.ActivityPage = .{ .session = session, .view = view, .direction = direction, .end = publication, .kinds = conversation };
                        for ([_]bool{ false, true }) |at_cursor| {
                            request.position = if (at_cursor) publication else 0;
                            request.ordinal = if (at_cursor) 1 else null;
                            if (damaged) {
                                try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, request));
                            } else {
                                const page = try store_core.activityPageForTesting(&storage, request);
                                if (!at_cursor) {
                                    const row = ActivityRow.at(&page, if (direction == .forward) ActivityRow.count(&page) - 1 else 0);
                                    try std.testing.expectEqual(publication, row.boundary(.forward).position);
                                    if (view == .grouped) try std.testing.expectEqual(3, row.steps.count) else try std.testing.expectEqual(1, row.item.ordinal);
                                }
                            }
                        }
                    }
                }
            }
            for (std.enums.values(activity_window.Window.Direction)) |direction| {
                var filtered: protocol.ActivityPage = .{ .session = session, .kinds = .initOne(.call), .direction = direction };
                const calls_only = try store_core.activityPageForTesting(&storage, filtered);
                try std.testing.expectEqual(calls.len, calls_only.count);
                for (calls_only.items[0..calls_only.count]) |*item| try std.testing.expect(item.value == .call);
                filtered.position = publication;
                filtered.ordinal = 1;
                try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, filtered));

                const forward = direction == .forward;
                const previous = if (forward) before else after;
                const next = if (forward) after else before;
                const first_ordinal: u64 = if (forward) 1 else 2;
                const last_ordinal: u64 = if (forward) 2 else 1;
                _ = try storage.openActivityContent(&.{ .session = session, .position = next, .ordinal = first_ordinal });
                for (std.enums.values(protocol.ActivityPage.View)) |view| {
                    var cursor: protocol.ActivityPage = .{ .session = session, .view = view, .direction = direction, .kinds = conversation, .limit = 1, .position = publication };
                    const skipped = try store_core.activityPageForTesting(&storage, cursor);
                    try std.testing.expectEqual(1, ActivityRow.count(&skipped));
                    try std.testing.expectEqual(next, ActivityRow.at(&skipped, 0).boundary(direction).position);
                    cursor.position = previous;
                    cursor.ordinal = last_ordinal;
                    try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, cursor));
                    if (view == .grouped) continue;
                    cursor.ordinal = first_ordinal;
                    const limited = try store_core.activityPageForTesting(&storage, cursor);
                    try std.testing.expect(limited.more);
                    try std.testing.expectEqual(1, limited.count);
                    try std.testing.expectEqual(previous, limited.items[0].position);
                    try std.testing.expectEqual(last_ordinal, limited.items[0].ordinal);
                }
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "Activity reports missing publication payloads in a migrated Store" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try old_store.openBeforeMail(case, &storage, &tmp);
            defer storage.close() catch unreachable;
            const session = try settleHostedItems(&storage, &tmp, &.{"{\"type\":\"web_search_call\",\"id\":\"ws1\",\"action\":{\"type\":\"search\",\"query\":\"zig\"}}"});
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var update = try completeConfiguration("payload-update", session.slice(), try canonicalCwd(std.testing.io, &workspace), "model-a");
            update.configuration.instructions = try testingBytesContent(&tmp, "payload-instructions", "instructions");
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try store_testing.submitTestMessageBound(&storage, &tmp, "payload-input", "payload-input", session.slice(), "propose", .{
                .skills = &.{.{ .name = "payload-skill", .bytes = "skill" }},
                .agents_md = &.{.{ .directory = "/payload", .text = "# AGENTS.md instructions for /payload\n\n<INSTRUCTIONS>\nRead this\n</INSTRUCTIONS>" }},
            });
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, binding, "payload-call", &.{.{ .item_id = "call", .name = "unknown", .encoded_call_id = "id", .decoded_call_id = "id", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
            var stop = try completeSessionStop("payload-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            const next = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state", .{});
            try store_testing.exec(&storage, "UPDATE session_revision SET refused_position=?1,refused_operation_id=?2,refused_at=1 WHERE revision=1", .{ next, binding.operation_id });
            try store_testing.exec(&storage, "UPDATE session_state SET next_position=next_position+1", .{});
            inline for (.{
                .{ .user, "conversation_entry", "content_id", "entry_kind=1 AND source_admission_id=(SELECT min(admission_id) FROM admission)" },
                .{ .assistant, "model_output_item", "message_content_id", "item_kind=2" },
                .{ .hosted_call, "model_output_item", "hosted_action", "item_kind=5" },
                .{ .stop, "command", "stopped_at", "stop_position IS NOT NULL" },
                .{ .instruction, "conversation_entry", "content_id", "entry_kind=2" },
                .{ .skill, "conversation_entry", "content_id", "entry_kind=4" },
                .{ .agents_md, "conversation_entry", "content_id", "entry_kind=5" },
                .{ .call, "model_output_item", "call_ordinal", "item_kind=3" },
                .{ .session_changed, "session_revision", "refused_at", "refused_position IS NOT NULL" },
            }) |row| {
                const kind, const table, const column, const predicate = row;
                const saved = try store_testing.queryU64(&storage, "SELECT " ++ column ++ " FROM " ++ table ++ " WHERE " ++ predicate, .{});
                try store_testing.exec(&storage, "UPDATE " ++ table ++ " SET " ++ column ++ "=NULL WHERE " ++ predicate, .{});
                for ([_]protocol.ActivityPage.View{ .grouped, .raw }) |view| {
                    const conversation = @import("../../activity_read.zig").conversation;
                    if (view == .grouped and (kind == .session_changed or !conversation.contains(kind))) continue;
                    const reads = @import("../domain/reads.zig");
                    const entry = try store_core.enterFixture(storage.testingLane(), .none);
                    defer entry.release();
                    const request: protocol.ActivityPage = .{ .session = session, .view = view, .kinds = if (view == .raw) .initOne(kind) else conversation };
                    var page: protocol.ActivityFacts = undefined;
                    var scratch: reads.ActivityQuery.Scratch = undefined;
                    var query: reads.ActivityQuery = .{ .io = std.testing.io, .item_reads = storage.testingLane().reportScratch(reads.ActivityItemReads), .request = &request, .page = &page, .scratch = &scratch };
                    defer query.deinit();
                    try std.testing.expectError(error.CorruptStore, @import("../transition.zig").run(&entry, reads.ActivityQuery, &query, .{}));
                    if (view == .grouped) try std.testing.expect(scratch.publication_failure != null);
                }
                try store_testing.exec(&storage, "UPDATE " ++ table ++ " SET " ++ column ++ "=?1 WHERE " ++ predicate, .{saved});
            }
        }
    }.run);
}

test "a malformed capture damages only reads that include it in a migrated Store" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try old_store.openBeforeMail(case, &storage, &tmp);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "capture-config");
            try store_testing.submitTestMessageBound(&storage, &tmp, "capture-input", "capture-input", session.slice(), "propose", .{
                .skills = &.{.{ .name = "audit", .bytes = "skill" }},
                .agents_md = &.{.{ .directory = "/project", .text = "# AGENTS.md instructions for /project\n\n<INSTRUCTIONS>\nRead this\n</INSTRUCTIONS>" }},
            });
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.settleAnswerTestTurn(&storage, &tmp, binding, "capture-answer", &.{.{ .encoded = "ok", .decoded = "ok" }});
            const captures: protocol.ActivityPage = .{ .session = session, .view = .raw, .kinds = .initMany(&.{ .agents_md, .skill }) };
            try std.testing.expectEqual(2, (try store_core.activityPageForTesting(&storage, captures)).count);
            inline for (.{
                .{ .skill, "directory='/unexpected'" },
                .{ .skill, "kind='agents_md'" },
                .{ .skill, "name=NULL" },
                .{ .agents_md, "directory=NULL" },
                .{ .agents_md, "directory_digest=NULL" },
                .{ .agents_md, "name='unexpected'" },
                .{ .agents_md, "position=1" },
            }) |change| {
                const kind, const damage = change;
                try store_testing.exec(&storage, "UPDATE context_capture SET " ++ damage ++ " WHERE kind='" ++ @tagName(kind) ++ "'", .{});
                try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, captures));
                try std.testing.expectError(error.SessionDamaged, testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full));
                try std.testing.expect(!storage.isFenced());
                const other: protocol.ActivityItem.Kind = if (kind == .skill) .agents_md else .skill;
                const page = try store_core.activityPageForTesting(&storage, .{ .session = session, .view = .raw, .kinds = .initOne(other) });
                try std.testing.expectEqual(1, page.count);
                try std.testing.expect(page.items[0].value == other);
                if (kind == .skill) {
                    try store_testing.exec(&storage, "UPDATE context_capture SET kind='skill',name='audit',directory=NULL WHERE admission_id IS NOT NULL", .{});
                } else {
                    try store_testing.exec(&storage, "UPDATE context_capture SET position=NULL,name=NULL,directory='/project',directory_digest=?1 WHERE admission_id IS NULL", .{store_testing.Blob{ .bytes = &protocol.contentDigest("/project") }});
                }
            }
            try std.testing.expectEqual(2, (try store_core.activityPageForTesting(&storage, captures)).count);
            std.testing.allocator.free(try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full));
        }
    }.run);
}

test "grouped Activity batch work stays bounded when one publication has many ordinals" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            for ([_]u64{ 10, 10_000 }) |calls| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "batch-config");
                const Stats = store_testing.HistoryStats;
                try Stats.beforeSeed(&storage);
                defer Stats.restore(&storage);
                const start = try store_testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{session.slice()});
                const content = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT instructions_content_id FROM head_settings session WHERE session_ref=?1", .{session.slice()});
                try store_testing.withoutForeignKeys(&storage, "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,attempt_ordinal,resolution_code,resolved_at,tool_set_id,context_window) " ++
                    "SELECT 1001,1001,?1,1,1,?2,0,1,'tool_proposals',1,(SELECT coalesce(loaded_tool_set_id,tool_set_id) FROM session_revision WHERE session_ref=?1 ORDER BY revision DESC LIMIT 1),?3", .{ session.slice(), start, @import("../../product_defaults.zig").unlisted_context_window });
                const digests = try std.testing.allocator.alloc([32]u8, calls);
                defer std.testing.allocator.free(digests);
                for (digests, 0..) |*digest, index| std.mem.writeInt(u256, digest, index, .little);
                try store_testing.withoutForeignKeys(&storage, "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,attempt_ordinal,item_id_digest,extras_content_id," ++
                    "call_ordinal,name_content_id,call_id_content_id,arguments_content_id,field_metadata,rejection_code,rejection_content_id,acceptance_position) " ++
                    sequence_to_first_argument ++
                    "SELECT 1001,value-1,?2,?3+value,3,1,substr(?5,32*(value-1)+1,32),?4,value-1,?4,10000+value,?4,zeroblob(120),'unknown_tool',?4,?3+?1+value FROM sequence", .{ calls, session.slice(), start, content, store_testing.Blob{ .bytes = std.mem.sliceAsBytes(digests) } });
                const end = start + 2 * calls;
                try store_testing.withoutForeignKeys(&storage, "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_position,outcome_at) VALUES(1001,?1,1001,1001,1001,'cancelled',?2,1)", .{ session.slice(), end + 1 });
                try store_testing.withoutForeignKeys(&storage, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,session_ref,admission_cutoff,action_cutoff,stop_position,stopped_at,parent_caused) " ++
                    sequence_to_first_argument ++
                    "SELECT value+1000000,3,?2,zeroblob(32),1,'accepted',0,0,value+1000000,?2,1,0,?3+value,1,0 FROM sequence", .{ calls, session.slice(), end + 1 });
                try store_testing.exec(&storage, "UPDATE session_state SET next_position=?1 WHERE session_ref=?2", .{ end + calls + 2, session.slice() });
                try store_testing.reloadIdentities(&storage);
                const conversation = @import("../../activity_read.zig").conversation;
                for (std.enums.values(Stats)) |stats| {
                    try stats.apply(&storage);
                    const tables = try Stats.ActivityTables.hold(&storage, if (stats == .stale) .history else .none);
                    defer tables.release();
                    if (engine.engine == .mysql) try Stats.ActivityTables.warmMetadata(&storage);
                    for ([_]protocol.ActivityPage{
                        .{ .session = session, .view = .grouped, .limit = 1, .kinds = conversation, .position = end - 1, .end = end },
                        .{ .session = session, .view = .grouped, .limit = 1, .kinds = conversation, .position = end, .end = end },
                        .{ .session = session, .position = end - 1, .end = end, .kinds = .initMany(&.{ .call, .hosted_call, .compacted, .stop }) },
                        .{ .session = session, .position = end - 1, .end = end, .kinds = .initMany(&.{ .assistant, .instruction, .skill, .agents_md, .admission, .received, .approval_requested, .session_changed }) },
                    }) |request| {
                        const ceiling: u64 = switch (engine.engine) {
                            .sqlite => if (stats == .stale) 2_000 else 2_500,
                            .mysql => 120,
                        };
                        var work: store_testing.ReadWork = .{};
                        try work.begin(engine, &storage);
                        defer work.cancel();
                        const page = try store_core.activityPageForTesting(&storage, request);
                        const units = try work.finish();
                        errdefer std.debug.print("page of {d} calls, {t}, {t} at {d}, {d} work units\n", .{ calls, stats, request.view, request.position, units });
                        try std.testing.expect(units > 0 and units <= ceiling);
                        if (request.view == .raw or request.position == end) try std.testing.expectEqual(0, ActivityRow.count(&page)) else {
                            try std.testing.expectEqual(1, ActivityRow.count(&page));
                            try std.testing.expectEqual(calls, ActivityRow.at(&page, 0).steps.count);
                        }
                    }
                }
            }
        }
    }.run);
}

test "grouped Activity charges only the requested details of a settled batch" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "query-config");
            try submitTestMessage(&storage, &tmp, "query-input", "input", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const size = protocol.ActivityPage.items;
            var ids: [3 * size][24]u8 = undefined;
            var calls: [ids.len]TestingCall = undefined;
            for (&calls, &ids, 0..) |*call, *id, i| {
                const text = try std.fmt.bufPrint(id, "query-{d}", .{i});
                call.* = .{ .item_id = text, .name = "unknown", .encoded_call_id = text, .decoded_call_id = text, .encoded_arguments = "", .decoded_arguments = "" };
            }
            try settleCallsForTesting(&storage, &tmp, binding, "query-calls", &calls);
            var stop = try completeSessionStop("query-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            const end = try store_testing.queryU64(&storage, "SELECT max(acceptance_position) FROM model_output_item", .{});
            var request: protocol.ActivityPage = .{ .view = .grouped, .end = end, .position = end - 1 };
            try request.session.set(session.slice());
            if (engine.engine == .mysql) try store_testing.HistoryStats.ActivityTables.warmMetadata(&storage);
            const summary = try readBounded(&storage, engine, request);
            try std.testing.expectEqual(calls.len, ActivityRow.at(&summary, 0).steps.count);
            try std.testing.expectEqual(0, summary.count);
            request.kinds = @import("../../activity_read.zig").conversation;
            request.position = end;
            request.ordinal = calls.len;
            try std.testing.expectEqual(0, ActivityRow.count(&try readBounded(&storage, engine, request)));
            for ([_]u64{ 0, calls.len + 1 }) |invalid| {
                request.ordinal = invalid;
                try std.testing.expectError(error.InvalidCursor, store_core.activityPageForTesting(&storage, request));
            }
            request.view = .expanded;
            for ([_]bool{ false, true }) |backward| {
                request.direction = if (backward) .backward else .forward;
                request.position = if (backward) 0 else end - 1;
                request.ordinal = null;
                for (0..2) |page_number| {
                    const details = try readBounded(&storage, engine, request);
                    try std.testing.expectEqual(size, details.count);
                    for (details.items[0..details.count], 0..) |*item, i| {
                        const offset = page_number * size + i;
                        try std.testing.expectEqual(end, item.position);
                        try std.testing.expectEqual(if (backward) calls.len - offset else offset + 1, item.ordinal);
                        try std.testing.expect(item.value == .tool_result);
                    }
                    request.position = end;
                    request.ordinal = details.items[details.count - 1].ordinal;
                }
            }
            try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=(SELECT rejection_content_id FROM model_output_item WHERE call_ordinal=0)", .{});
            try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, request));
        }

        noinline fn readBounded(storage: *Store, engine: *store_testing.Case, request: protocol.ActivityPage) !protocol.ActivityFacts {
            var work: store_testing.ReadWork = .{};
            try work.begin(engine, storage);
            defer work.cancel();
            const page = try store_core.activityPageForTesting(storage, request);
            const units = try work.finish();
            const ceiling: u64 = switch (engine.engine) {
                .sqlite => if (request.view == .expanded) 10_000 else 2_500,
                .mysql => if (request.view == .expanded) 600 else 160,
            };
            errdefer std.debug.print("{t} {t} page at {d}, {d} work units, ceiling {d}\n", .{ request.view, request.direction, request.position, units, ceiling });
            try std.testing.expect(units > 0 and units <= ceiling);
            return page;
        }
    }.run);
}
