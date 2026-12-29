const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const rsql = @import("../rsql.zig");
const Store = store_core.Store;
const reads_domain = @import("../domain/reads.zig");
const report_domain = @import("../domain/report.zig");
const session_report = @import("../../session_report.zig");
const session_report_read_domain = @import("../domain/session_report_read.zig");
const store_testing = @import("../testing.zig");
const TestingAnswerPart = store_testing.TestingAnswerPart;
const answerTestTurn = store_testing.answerTestTurn;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const TestingReportReply = shared_fixtures.TestingReportReply;
const TwinRounds = shared_fixtures.TwinRounds;
const completeSessionStop = shared_fixtures.completeSessionStop;
const configureTestSessionAsk = shared_fixtures.configureTestSessionAsk;
const testingBytesContent = shared_fixtures.testingBytesContent;
const testingContent = shared_fixtures.testingContent;
const testingFullHistory = shared_fixtures.testingFullHistory;
const testingSessionReportWithProfile = shared_fixtures.testingSessionReportWithProfile;

test "Full revisions own repeated content once and render semantic settings" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var initial = try completeConfiguration("revision-owner-1", "", workspace, "model-a");
            initial.configuration.tools.state = .value;
            initial.configuration.tools = try .of(&.{"bash"});
            initial.configuration.permission_mode.state = .value;
            try initial.configuration.permission_mode.value.set("ask");
            initial.configuration.instructions = try testingContent(&tmp, "revision-owner-instructions", 1, 64 * 1024);
            const schema_a = "{}";
            initial.configuration.output_schema = try testingBytesContent(&tmp, "revision-owner-schema-a", schema_a);
            defer initial.removeTemporaryContent(std.testing.io) catch unreachable;
            const created_session_0_reply = try storage.configure(&initial, .{});
            try std.testing.expect(created_session_0_reply == .accepted);
            const created_session_0 = created_session_0_reply.accepted.session;

            var second: wire_request.ConfigureCommand = .{};
            try second.key.set("revision-owner-2");
            try second.session.set(created_session_0.slice());
            second.configuration.tools.state = .value;
            second.configuration.tools.count = 0;
            second.configuration.permission_mode.state = .value;
            try second.configuration.permission_mode.value.set("bypass");
            const schema_b = "{\"type\":\"object\"}";
            second.configuration.output_schema = try testingBytesContent(&tmp, "revision-owner-schema-b", schema_b);
            defer second.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(try storage.configure(&second, .{}) == .accepted);

            var third: wire_request.ConfigureCommand = .{};
            try third.key.set("revision-owner-3");
            try third.session.set(created_session_0.slice());
            third.configuration.tools.state = .value;
            third.configuration.tools = try .of(&.{"bash"});
            third.configuration.output_schema = try testingBytesContent(&tmp, "revision-owner-schema-a-again", schema_a);
            defer third.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(try storage.configure(&third, .{}) == .accepted);

            var fourth: wire_request.ConfigureCommand = .{};
            try fourth.key.set("revision-owner-4");
            try fourth.session.set(created_session_0.slice());
            fourth.configuration.tools.state = .value;
            fourth.configuration.tools.count = 0;
            try std.testing.expect(try storage.configure(&fourth, .{}) == .accepted);

            var fifth: wire_request.ConfigureCommand = .{};
            try fifth.key.set("revision-owner-5");
            try fifth.session.set(created_session_0.slice());
            fifth.configuration.instructions = try testingBytesContent(&tmp, "revision-owner-instructions-schema-a", schema_a);
            defer fifth.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(try storage.configure(&fifth, .{}) == .accepted);

            const full = try testingSessionReportWithProfile(&storage, &tmp, created_session_0.slice(), 512 * 1024, .full);
            defer std.testing.allocator.free(full);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, full, .{});
            defer parsed.deinit();
            const revisions = parsed.value.object.get("full").?.object.get("session_revisions").?.array.items;
            try std.testing.expectEqual(@as(usize, 5), revisions.len);

            const first = revisions[0].object;
            const first_instructions = first.get("instructions").?.object;
            try std.testing.expectEqual(@as(usize, 64 * 1024), first_instructions.get("text").?.string.len);
            for (first_instructions.get("text").?.string) |byte| try std.testing.expectEqual(@as(u8, 1), byte);
            try std.testing.expectEqualStrings(schema_a, first.get("output_schema").?.object.get("text").?.string);

            for (revisions[1..4]) |revision| {
                const owner = revision.object.get("instructions").?.object.get("owner").?.object;
                try std.testing.expectEqualStrings("1", owner.get("revision").?.string);
                try std.testing.expectEqualStrings("instructions", owner.get("field").?.string);
                try std.testing.expect(revision.object.get("tools_mask") == null);
                try std.testing.expectEqualStrings("bypass", revision.object.get("permission_mode").?.string);
            }
            const fifth_instruction_owner = revisions[4].object.get("instructions").?.object.get("owner").?.object;
            try std.testing.expectEqualStrings("1", fifth_instruction_owner.get("revision").?.string);
            try std.testing.expectEqualStrings("output_schema", fifth_instruction_owner.get("field").?.string);
            const third_schema_owner = revisions[2].object.get("output_schema").?.object.get("owner").?.object;
            try std.testing.expectEqualStrings("1", third_schema_owner.get("revision").?.string);
            try std.testing.expectEqualStrings("output_schema", third_schema_owner.get("field").?.string);
            const fourth_schema_owner = revisions[3].object.get("output_schema").?.object.get("owner").?.object;
            try std.testing.expectEqualStrings("1", fourth_schema_owner.get("revision").?.string);
            try std.testing.expectEqualStrings("output_schema", fourth_schema_owner.get("field").?.string);

            const expected_tools = [_][]const []const u8{
                &.{"bash"},
                &.{},
                &.{"bash"},
                &.{},
                &.{},
            };
            for (revisions, expected_tools) |revision, expected| {
                const tools = revision.object.get("tools").?.array.items;
                try std.testing.expectEqual(expected.len, tools.len);
                for (tools, expected) |actual, name| try std.testing.expectEqualStrings(name, actual.string);
            }
        }
    }.run);
}

test "Full and both Work reads agree on the stop for each excluded Message" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "exclusions");
            try answerTestTurn(&storage, &tmp, session.slice(), "applied", &.{.{ .encoded = "done", .decoded = "done" }});
            const exclusions = [_]struct { message: []const u8, first: []const u8, repeat: []const u8 }{
                .{ .message = "one", .first = "z-first", .repeat = "a-repeat" },
                .{ .message = "two", .first = "y-next", .repeat = "b-repeat" },
            };
            for (exclusions) |input| {
                try submitTestMessage(&storage, &tmp, input.message, input.message, session.slice(), input.message);
                var first = try completeSessionStop(input.first, session.slice());
                var repeat = try completeSessionStop(input.repeat, session.slice());
                try std.testing.expect(storage.stopSession(&first, .{}) == .accepted);
                try std.testing.expect(storage.stopSession(&repeat, .{}) == .accepted);
                const stops = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.stop), .direction = .backward, .limit = 2 });
                try std.testing.expectEqual(2, stops.count);
                const original = &stops.items[1];
                try std.testing.expectEqualStrings(input.first, original.value.stop.key.slice());
                try std.testing.expectEqual(original.value.stop.cutoff, stops.items[0].value.stop.cutoff);
                const work = try shared_fixtures.compareWorkForTesting(&storage, session.slice());
                try work.status;
                try std.testing.expectEqual(original.position, work.staged.inputs.excluded.?.stop_position);
                try std.testing.expectEqual(original.value.stop.cutoff, work.staged.inputs.excluded.?.admission);
            }
            try submitTestMessage(&storage, &tmp, "pending", "pending", session.slice(), "pending");
            const pending = try shared_fixtures.compareWorkForTesting(&storage, session.slice());
            try pending.status;
            try std.testing.expect(pending.staged.inputs.oldest_pending != null and pending.staged.inputs.excluded == null);

            const full = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(full);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, full, .{});
            defer parsed.deinit();
            const messages = parsed.value.object.get("full").?.object.get("messages").?.array.items;
            try std.testing.expectEqual(exclusions.len + 2, messages.len);
            for (exclusions, messages[1 .. messages.len - 1]) |input, message| {
                try std.testing.expectEqualStrings(input.message, message.object.get("command_key").?.string);
                try std.testing.expectEqualStrings(input.first, message.object.get("exclusion").?.object.get("command_key").?.string);
            }
            const applied = messages[0].object;
            const last = messages[messages.len - 1].object;
            try std.testing.expectEqualStrings("applied", applied.get("application").?.string);
            try std.testing.expect(applied.get("exclusion").? == .null);
            try std.testing.expectEqualStrings("pending", last.get("application").?.string);
            try std.testing.expect(last.get("exclusion").? == .null);
            try std.testing.expect((try store_testing.observeCommandForTesting(&storage, applied.get("command_key").?.string)).kind.message.?.queue.?.state == .completed);
            try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "pending")).kind.message.?.queue.?.state == .queued);
        }
    }.run);
}

test "Full attributes unbound Messages to the earliest covering stop" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "stop-merge-config");

            try submitTestMessage(&storage, &tmp, "stop-merge-message-1-file", "stop-merge-message-1", session.slice(), "one");
            var first_stop = try completeSessionStop("z-first-stop", session.slice());
            try std.testing.expect(storage.stopSession(&first_stop, .{}) == .accepted);
            var same_cutoff_stop = try completeSessionStop("a-second-stop", session.slice());
            try std.testing.expect(storage.stopSession(&same_cutoff_stop, .{}) == .accepted);

            try submitTestMessage(&storage, &tmp, "stop-merge-message-2-file", "stop-merge-message-2", session.slice(), "two");
            var later_stop = try completeSessionStop("m-third-stop", session.slice());
            try std.testing.expect(storage.stopSession(&later_stop, .{}) == .accepted);

            const full = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(full);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, full, .{});
            defer parsed.deinit();
            const messages = parsed.value.object.get("full").?.object.get("messages").?.array.items;
            try std.testing.expectEqual(@as(usize, 2), messages.len);
            try std.testing.expectEqualStrings("z-first-stop", messages[0].object.get("exclusion").?.object.get("command_key").?.string);
            try std.testing.expectEqualStrings("m-third-stop", messages[1].object.get("exclusion").?.object.get("command_key").?.string);
            const first_observation = (try store_testing.observeCommandForTesting(&storage, "stop-merge-message-1")).kind.message.?.queue.?.state.excluded;
            const second_observation = (try store_testing.observeCommandForTesting(&storage, "stop-merge-message-2")).kind.message.?.queue.?.state.excluded;
            try std.testing.expectEqualStrings("session_stopped", first_observation.code.slice());
            try std.testing.expectEqualStrings("session_stopped", second_observation.code.slice());
        }
    }.run);
}

const FailingList = struct {
    pub const S = rsql.Page(.{
        .arms = &.{.{ .on = .{ .index = "turn_session_latest" }, .alias = "t", .columns = "abs(-9223372036854775808+0*t.turn_id) AS failing" }},
        .Row = struct { turn_id: rsql.Positive, failing: u64 },
        .take = 256,
    });
    pub const failed = error.TurnReadFailed;
    pub const list = session_report.FullList.turns;
    pub const kept_rows = 0;

    pub fn values(_: *const S.Row, _: anytype) error{}!session_report.FullRow {
        unreachable;
    }
};

fn expectListError(comptime L: type, comptime prefix: []const u8) !void {
    const message = comptime report_domain.listError(L).?;
    try std.testing.expectEqualStrings(prefix, message[0..@min(prefix.len, message.len)]);
}

test "a Full list declares its statement, list and values, and each group of hooks whole, and nothing else" {
    const Stray = struct {
        pub const S = FailingList.S;
        pub const failed = FailingList.failed;
        pub const list = FailingList.list;
        pub const kept_rows = 0;
        pub const values = FailingList.values;
        pub const chunk_limit = 4;
    };
    const Half = struct {
        pub const S = FailingList.S;
        pub const failed = FailingList.failed;
        pub const list = FailingList.list;
        pub const kept_rows = 0;
        pub const values = FailingList.values;
        pub const State = struct {};
    };
    const Hidden = struct {
        pub const S = FailingList.S;
        pub const failed = FailingList.failed;
        pub const list = FailingList.list;
        pub const kept_rows = 0;
        pub const values = FailingList.values;
        pub const State = struct {};
        fn check(_: *State, _: *const S.Row) error{}!void {}
    };
    const Missing = struct {
        pub const S = FailingList.S;
        pub const failed = FailingList.failed;
        pub const kept_rows = 0;
        pub const values = FailingList.values;
    };
    try std.testing.expect(comptime report_domain.listError(FailingList) == null);
    try expectListError(Stray, "a Full list declares only its statement, failed, list, kept_rows, values and its hooks, not chunk_limit: ");
    try expectListError(Half, "a Full list declares all of a group of hooks or none: check in ");
    try expectListError(Hidden, "a Full list declares all of a group of hooks or none: check in ");
    try expectListError(Missing, "a Full list declares pub list: ");
}

test "Full history answers a list's first check before a later list's failed step in its round" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |check| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSessionAsk(&storage, "first-check-config");
                const answer = [_]TestingAnswerPart{.{ .encoded = "hello", .decoded = "hello" }};
                try answerTestTurn(&storage, &tmp, session.slice(), "first-check", &answer);
                if (check) try store_testing.exec(&storage, "DELETE FROM conversation_entry WHERE entry_kind=3", .{});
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
                var pages = report_domain.FullPages.init(session.slice(), &reply);
                defer pages.deinit();
                const group = a.lane.reportScratch(report_domain.FullRun(.{ report_domain.Conversation, FailingList }));
                group.init(session.slice(), &pages.output);
                group.queue(&a);
                try std.testing.expectError(if (check) error.CorruptStore else error.TurnReadFailed, group.receive(&a, a.run()));
            }
        }
    }.run);
}

const FullReader = enum {
    blocking,
    live,

    fn read(reader: FullReader, storage: *Store, session: []const u8, capture: *report_domain.SessionReportCapture) !void {
        var reply: TestingReportReply = .{ .capture = capture, .execution = .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 } };
        if (reader == .blocking) return storage.readSessionReport(session, .full, &reply);
        const page = try @import("../../os/pages.zig").Mapped(session_report_read_domain.CurrentPage).map();
        defer page.unmap();
        page.value.* = .{ .session = session, .full = &reply };
        defer page.value.deinit();
        return storage.bindToRef(session).post(&page.value.loan, session, .direct);
    }
};

test "Full Conversation damage takes precedence over scratch exhaustion while writing Turns" {
    try store_testing.forEachEngine(struct {
        storage: *Store,
        session: []const u8,
        root: []const u8,

        const turn = "],\"turns\":[{\"turn\":\"";

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "assistant-entry-config");
            const answer = [_]TestingAnswerPart{.{ .encoded = "hello", .decoded = "hello" }};
            try answerTestTurn(&storage, &tmp, session.slice(), "assistant-entry", &answer);
            const body = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1 << 20, .full);
            defer std.testing.allocator.free(body);
            const turns = std.mem.indexOf(u8, body, turn).?;
            const assistant = std.mem.lastIndexOf(u8, body[0..turns], ",{\"ordinal\":").?;
            var root: [protocol.max_store_bytes]u8 = undefined;
            const length = try tmp.dir.realPath(std.testing.io, &root);
            const fixture: @This() = .{ .storage = &storage, .session = session.slice(), .root = root[0..length] };
            try fixture.check(null, null);
            try fixture.check(error.ReportScratchExhausted, turns);
            try store_testing.exec(&storage, "DELETE FROM conversation_entry WHERE entry_kind=3", .{});
            try fixture.check(error.SessionDamaged, null);
            try fixture.check(error.SessionDamaged, assistant);
        }

        fn check(self: @This(), expected: ?anyerror, exhaust_at_turns: ?usize) !void {
            var used = std.atomic.Value(u64).init(0);
            for (std.enums.values(FullReader)) |reader| {
                var capture: report_domain.SessionReportCapture = .{ .io = self.storage.io, .writer = null, .budget = .{ .used = &used, .limit = 1 << 20 } };
                try capture.create(self.root, 1, false);
                {
                    defer capture.deinit();
                    if (exhaust_at_turns) |start| {
                        const offset = start + turn.len;
                        const padding: [2 * capture.buffer.len]u8 = @splat(' ');
                        const fill = padding.len - offset % capture.buffer.len;
                        capture.budget.limit = fill + offset - capture.buffer.len;
                        try capture.append(padding[0..fill]);
                    }
                    const result = reader.read(self.storage, self.session, &capture);
                    if (exhaust_at_turns != null) {
                        try std.testing.expectEqual(capture.budget.limit, used.load(.acquire));
                        try std.testing.expect(std.mem.endsWith(u8, capture.buffer[0..capture.buffered], turn));
                    }
                    if (expected) |err| try std.testing.expectError(err, result) else try result;
                }
                try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
                try std.testing.expect(!self.storage.isFenced());
            }
        }
    }.run);
}

test "Full reports verify empty text without reading a payload" {
    try store_testing.forEachEngine(struct {
        const keys = [_][]const u8{ "first", "second", "middle", "third", "fourth", "last" };
        const texts = [_][]const u8{ "", "", @as([4095]u8, @splat('x')) ++ "\"\n", "", "", "tail" };

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "empty-text-config");
            var root: [protocol.max_store_bytes]u8 = undefined;
            const length = try tmp.dir.realPath(std.testing.io, &root);
            const before = storage.testing_content_work.content_rounds;
            std.testing.allocator.free(try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1 << 20, .current));
            const head = storage.testing_content_work.content_rounds - before;
            for (keys, texts, 1..) |key, text, count| {
                try submitTestMessage(&storage, &tmp, key, key, session.slice(), text);
                if (count == 2) try check(&storage, session.slice(), root[0..length], head, count);
            }
            try check(&storage, session.slice(), root[0..length], head + 4, keys.len);
            try store_testing.handDelete(&storage, "UPDATE content SET byte_length=0 WHERE content_id=(SELECT content_id FROM admission WHERE command_key='last')", .{});
            try check(&storage, session.slice(), root[0..length], head + 3, null);
        }

        fn check(storage: *Store, session: []const u8, root: []const u8, rounds: u16, count: ?usize) !void {
            var used = std.atomic.Value(u64).init(0);
            for (std.enums.values(FullReader)) |reader| {
                var capture: report_domain.SessionReportCapture = .{ .io = storage.io, .writer = null, .budget = .{ .used = &used, .limit = 1 << 20 } };
                try capture.create(root, 1, false);
                {
                    defer capture.deinit();
                    const before = storage.testing_content_work.content_rounds;
                    const result = reader.read(storage, session, &capture);
                    try std.testing.expectEqual(rounds, storage.testing_content_work.content_rounds - before);
                    if (count) |expected| {
                        try result;
                        var report = try capture.seal();
                        defer report.deinit();
                        var bytes: [report_domain.SessionReport.read_window_bytes]u8 = undefined;
                        const body = bytes[0..try report.read(0, &bytes)];
                        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
                        defer parsed.deinit();
                        const messages = parsed.value.object.get("full").?.object.get("messages").?.array.items;
                        try std.testing.expectEqual(expected, messages.len);
                        for (messages, 0..) |message, i| {
                            try std.testing.expectEqualStrings(keys[i], message.object.get("command_key").?.string);
                            try std.testing.expectEqualStrings(texts[i], message.object.get("content").?.object.get("text").?.string);
                        }
                    } else {
                        try std.testing.expectError(error.SessionDamaged, result);
                        try std.testing.expect(used.load(.acquire) > 0);
                    }
                }
                try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "Full history verifies text across message pages and refuses damage on the last page" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "digest-config");
            const keys = [_][]const u8{ "one", "two", "three", "four", "five", "six", "seven", "eight", "nine" };
            var text: [4100]u8 = @splat('d');
            text[2047] = '\n';
            text[2048] = '"';
            text[4095] = '\\';
            for (keys, 0..) |key, index| {
                text[4096] = @intCast('a' + index);
                try submitTestMessage(&storage, &tmp, key, key, session.slice(), &text);
            }
            const before = storage.testing_content_work.rounds;
            const content_before = storage.testing_content_work.content_rounds;
            std.testing.allocator.free(try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1 << 20, .current));
            const head = storage.testing_content_work.rounds - before;
            const head_content = storage.testing_content_work.content_rounds - content_before;
            var root: [protocol.max_store_bytes]u8 = undefined;
            const length = try tmp.dir.realPath(std.testing.io, &root);
            var used = std.atomic.Value(u64).init(0);
            const page = try @import("../../os/pages.zig").Mapped(session_report_read_domain.CurrentPage).map();
            defer page.unmap();
            for ([_]bool{ false, true }) |fault| {
                var capture: report_domain.SessionReportCapture = .{ .io = storage.io, .writer = null, .budget = .{ .used = &used, .limit = 1 << 20 } };
                try capture.create(root[0..length], 2, false);
                defer capture.deinit();
                var reply: TestingReportReply = .{ .capture = &capture, .execution = .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 } };
                page.value.* = .{ .session = session.slice(), .full = &reply };
                defer page.value.deinit();
                const lane = storage.bindToRef(session.slice());
                const windows = storage.testing_content_work.content_rounds;
                if (fault) {
                    try store_testing.zeroContent(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key='nine'");
                    try std.testing.expectError(error.SessionDamaged, lane.post(&page.value.loan, session.slice(), .direct));
                    try std.testing.expectEqual(head_content + 3 * keys.len, storage.testing_content_work.content_rounds - windows);
                    try std.testing.expectError(error.SessionDamaged, testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1 << 20, .full));
                    try std.testing.expect(!storage.isFenced());
                    continue;
                }
                const rounds = storage.testing_content_work.rounds;
                try lane.post(&page.value.loan, session.slice(), .direct);
                try std.testing.expectEqual(head + 8, storage.testing_content_work.rounds - rounds);
                try std.testing.expectEqual(head_content + 3 * keys.len, storage.testing_content_work.content_rounds - windows);
                var sealed = try capture.seal();
                defer sealed.deinit();
                var bytes: [report_domain.SessionReport.read_window_bytes]u8 = undefined;
                const body = bytes[0..try sealed.read(0, &bytes)];
                const direct = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1 << 20, .full);
                defer std.testing.allocator.free(direct);
                try std.testing.expectEqualStrings(direct, body);
                const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
                defer parsed.deinit();
                const messages = parsed.value.object.get("full").?.object.get("messages").?.array.items;
                try std.testing.expectEqual(keys.len, messages.len);
                for (messages, keys, 0..) |message, key, index| {
                    text[4096] = @intCast('a' + index);
                    try std.testing.expectEqualStrings(key, message.object.get("command_key").?.string);
                    try std.testing.expectEqualStrings(&text, message.object.get("content").?.object.get("text").?.string);
                }
            }
            try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
        }
    }.run);
}

test "Full history takes a round per chunk" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const populations = [_]struct { operations: usize, rounds: u32 }{
                .{ .operations = 1, .rounds = 6 },
                .{ .operations = 4, .rounds = 8 },
                .{ .operations = 5, .rounds = 11 },
            };
            const offers = [_][]const []const u8{ &.{"bash"}, &.{}, &.{"find_tools"}, &.{ "bash", "find_tools" }, &.{"web_search"} };
            for (populations) |population| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSessionAsk(&storage, "history-rounds-config");
                const answer = [_]TestingAnswerPart{.{ .encoded = "hello", .decoded = "hello" }};
                inline for (0..offers.len) |index| {
                    if (index < population.operations) {
                        if (index != 0) {
                            var update: wire_request.ConfigureCommand = .{};
                            update.session = session;
                            try update.key.set(std.fmt.comptimePrint("history-tools-{d}", .{index}));
                            update.configuration.tools = try .of(offers[index]);
                            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
                        }
                        try answerTestTurn(&storage, &tmp, session.slice(), std.fmt.comptimePrint("history-rounds-{d}", .{index}), &answer);
                    }
                }
                var rounds: u32 = 0;
                const content_before = storage.testing_content_work.content_rounds;
                const bytes = try testingFullHistory(&storage, &tmp, session.slice(), &rounds);
                defer std.testing.allocator.free(bytes);
                const report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                defer report.deinit();
                const operations = report.value.object.get("full").?.object.get("model_operations").?.array.items;
                try std.testing.expectEqual(population.operations, operations.len);
                for (operations, offers[0..population.operations]) |operation, expected| {
                    const names = operation.object.get("offered_tools").?.array.items;
                    try std.testing.expectEqual(expected.len, names.len);
                    for (expected, names) |name, actual| try std.testing.expectEqualStrings(name, actual.string);
                }
                try std.testing.expectEqual(population.rounds, rounds);
                try std.testing.expectEqual(@as(u16, @intCast(2 * population.operations)), storage.testing_content_work.content_rounds - content_before);
            }
        }
    }.run);
}

test "Full revision queries bound the rows MySQL must drain after a streaming stop" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "revision-drain");
            for (2..9) |revision| {
                var key: [32]u8 = undefined;
                var change: wire_request.ConfigureCommand = .{};
                try change.key.set(try std.fmt.bufPrint(&key, "revision-drain-{d}", .{revision}));
                try change.session.set(session.slice());
                change.configuration.instructions = try testingBytesContent(&tmp, key[0..change.key.len], key[0..change.key.len]);
                try std.testing.expect(try storage.configure(&change, .{}) == .accepted);
            }
            const Rows = struct {
                count: usize = 0,
                valid: bool = true,
                after: report_domain.full_revisions.Args,
                decoded: report_domain.full_revisions.Row = undefined,

                pub fn visit(rows: *@This(), row: *const report_domain.full_revisions.Row) bool {
                    const next = report_domain.full_revisions.next(rows.after, row) orelse {
                        rows.valid = false;
                        return false;
                    };
                    rows.after = next;
                    rows.count += 1;
                    return true;
                }
            };
            const entry = try store_core.enterFixture(storage.testingLane(), .none);
            defer entry.release();
            var a: reads_domain.ReadAccess = .open(&entry);
            defer a.deinit();
            for ([_]u64{ 0, 2 }) |after| {
                var rows: Rows = .{ .after = .{ .session = session.slice(), .revision = after } };
                a.readEach(report_domain.full_revisions, rows.after, 256 + 1, &rows);
                try a.run();
                try std.testing.expect(rows.valid);
                try std.testing.expectEqual(@as(usize, 3), rows.count);
            }
        }
    }.run);
}

test "Full revision owners pin both covering indexes in both dialects" {
    const full_revisions = report_domain.full_revisions;
    inline for (.{ "instructions", "output_schema" }) |field| {
        const index = "session_revision_" ++ field;
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, full_revisions.sql, "INDEXED BY " ++ index));
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, comptime full_revisions.mysql.prepared(), "FORCE INDEX (" ++ index ++ ")"));
        const own_instructions = "SELECT min(revision)*2 FROM session_revision INDEXED BY session_revision_instructions WHERE session_ref=?1 AND instructions_content_id=r." ++ field ++ "_content_id";
        const own_schema = "SELECT min(revision)*2+1 FROM session_revision INDEXED BY session_revision_output_schema WHERE session_ref=?1 AND output_schema_content_id=r." ++ field ++ "_content_id";
        try std.testing.expect(std.mem.indexOf(u8, full_revisions.sql, own_instructions) != null);
        try std.testing.expect(std.mem.indexOf(u8, full_revisions.sql, own_schema) != null);
    }
}

test "Full revisions show each content whole where it first occurs" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Shape = enum { mixed, same, many };
            const largest_history = 160;
            const content_capacity = largest_history + 11;
            for ([_]Shape{ .mixed, .same, .many }, [_]usize{ 70, 130, largest_history }) |shape, revisions| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const other = try configureTestSessionAsk(&storage, "owners-other");
                const session = try configureTestSessionAsk(&storage, "owners-session");
                const texts = try std.testing.allocator.alloc([32]u8, content_capacity);
                defer std.testing.allocator.free(texts);
                const lengths = try std.testing.allocator.alloc(usize, content_capacity);
                defer std.testing.allocator.free(lengths);
                lengths[0] = 0;
                for (1..11) |index| {
                    lengths[index] = (try std.fmt.bufPrint(&texts[index], "{{\"title\":\"old {d}\"}}", .{index})).len;
                    var key: [48]u8 = undefined;
                    var reconfigure: wire_request.ConfigureCommand = .{};
                    try reconfigure.key.set(try std.fmt.bufPrint(&key, "owners-other-{d}", .{index}));
                    try reconfigure.session.set(other.slice());
                    reconfigure.configuration.instructions = try testingBytesContent(&tmp, try std.fmt.bufPrint(&key, "owners-other-i-{d}", .{index}), texts[index][0..lengths[index]]);
                    try std.testing.expect(try storage.configure(&reconfigure, .{}) == .accepted);
                }
                const instructions = try std.testing.allocator.alloc(?usize, revisions + 1);
                defer std.testing.allocator.free(instructions);
                const output_schema = try std.testing.allocator.alloc(?usize, revisions + 1);
                defer std.testing.allocator.free(output_schema);
                instructions[1] = 0;
                output_schema[1] = null;
                var fresh: usize = 11;
                const held = try std.testing.allocator.alloc(bool, content_capacity);
                defer std.testing.allocator.free(held);
                @memset(held, false);
                held[0] = true;
                var distinct: usize = 1;
                for (2..revisions + 1) |revision| {
                    instructions[revision] = if (shape == .same) 1 else switch (revision % 5) {
                        0 => 1 + (revision * 7) % 10,
                        1 => instructions[revision - 3],
                        else => blk: {
                            lengths[fresh] = (try std.fmt.bufPrint(&texts[fresh], "{{\"title\":\"fresh {d}\"}}", .{revision})).len;
                            fresh += 1;
                            break :blk fresh - 1;
                        },
                    };
                    output_schema[revision] = if (shape == .same) null else switch (revision % 3) {
                        0 => null,
                        1 => instructions[revision],
                        else => 1 + (revision * 3) % 10,
                    };
                    for ([_]?usize{ instructions[revision], output_schema[revision] }) |text| if (text) |index| if (!held[index]) {
                        held[index] = true;
                        distinct += 1;
                    };
                    var key: [48]u8 = undefined;
                    var reconfigure: wire_request.ConfigureCommand = .{};
                    try reconfigure.key.set(try std.fmt.bufPrint(&key, "owners-revision-{d}", .{revision}));
                    try reconfigure.session.set(session.slice());
                    const i = instructions[revision].?;
                    reconfigure.configuration.instructions = try testingBytesContent(&tmp, try std.fmt.bufPrint(&key, "owners-i-{d}", .{revision}), texts[i][0..lengths[i]]);
                    if (output_schema[revision]) |o| {
                        reconfigure.configuration.output_schema = try testingBytesContent(&tmp, try std.fmt.bufPrint(&key, "owners-s-{d}", .{revision}), texts[o][0..lengths[o]]);
                    } else reconfigure.configuration.output_schema.state = .explicit_null;
                    try std.testing.expect(try storage.configure(&reconfigure, .{}) == .accepted);
                }
                try std.testing.expect(if (shape == .same) distinct == 2 else distinct > 10);
                const full = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 64 * 1024 * 1024, .full);
                defer std.testing.allocator.free(full);
                var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, full, .{});
                defer parsed.deinit();
                const listed = parsed.value.object.get("full").?.object.get("session_revisions").?.array.items;
                try std.testing.expectEqual(revisions, listed.len);
                const owners = try std.testing.allocator.alloc(?report_domain.ContentOwner, content_capacity);
                defer std.testing.allocator.free(owners);
                @memset(owners, null);
                for (listed, 1..) |row, revision| {
                    try std.testing.expectEqualStrings(try std.fmt.allocPrint(parsed.arena.allocator(), "{d}", .{revision}), row.object.get("revision").?.string);
                    for ([_]?usize{ instructions[revision], output_schema[revision] }, [_]session_report.RevisionField{ .instructions, .output_schema }) |text, field| {
                        const shown = row.object.get(@tagName(field)).?;
                        const index = text orelse {
                            try std.testing.expect(shown == .null);
                            continue;
                        };
                        const here: report_domain.ContentOwner = .{ .revision = revision, .field = field };
                        const owner = owners[index] orelse blk: {
                            owners[index] = here;
                            break :blk here;
                        };
                        if (owner.revision == here.revision and owner.field == here.field) {
                            try std.testing.expectEqualStrings(texts[index][0..lengths[index]], shown.object.get("text").?.string);
                        } else {
                            const reference = shown.object.get("owner").?.object;
                            try std.testing.expectEqualStrings(try std.fmt.allocPrint(parsed.arena.allocator(), "{d}", .{owner.revision}), reference.get("revision").?.string);
                            try std.testing.expectEqualStrings(@tagName(owner.field), reference.get("field").?.string);
                        }
                    }
                }
                const again = try testingSessionReportWithProfile(&storage, &tmp, other.slice(), 64 * 1024 * 1024, .full);
                defer std.testing.allocator.free(again);
                var reparsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, again, .{});
                defer reparsed.deinit();
                const others = reparsed.value.object.get("full").?.object.get("session_revisions").?.array.items;
                try std.testing.expectEqual(@as(usize, 11), others.len);
                for (others[1..], 1..) |row, index| {
                    try std.testing.expectEqualStrings(texts[index][0..lengths[index]], row.object.get("instructions").?.object.get("text").?.string);
                }
            }
        }
    }.run);
}

test "Full Message projection work does not multiply Messages by stops, in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const baseline = try measure(case, 32, 32);
            const more_messages = try measure(case, 128, 32);
            const more_stops = try measure(case, 32, 128);
            const both_larger = try measure(case, 128, 128);
            std.testing.expect(more_messages > baseline and more_stops == baseline and both_larger == more_messages) catch |err| {
                std.debug.print("rounds: {d} {d} {d} {d}\n", .{ baseline, more_messages, more_stops, both_larger });
                return err;
            };
        }

        fn measure(engine: *store_testing.Case, message_count: usize, stop_count: usize) !u16 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "full-scale-config");
            for (1..message_count + 1) |index| {
                var key: [32]u8 = undefined;
                const command_key = try std.fmt.bufPrint(&key, "message-{d}", .{index});
                try store_testing.withoutForeignKeys(&storage, "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admitted_at,admission_position,source_kind) " ++
                    "VALUES(?1,?2,?3,1,1,?4,1)", .{ index, session.slice(), command_key, 1000 + index });
            }
            const last_command = try store_testing.queryU64(&storage, "SELECT coalesce(max(command_seq),0) FROM command", .{});
            for (1..stop_count + 1) |index| {
                var key: [32]u8 = undefined;
                const command = try std.fmt.bufPrint(&key, "stop-{d}", .{index});
                try store_testing.withoutForeignKeys(&storage, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,session_ref,selected_turn_id,admission_cutoff,action_cutoff,stop_position,stopped_at,parent_caused) " ++
                    "VALUES(?1,3,?2,zeroblob(32),1,'accepted',0,0,?3,?2,NULL,?4,0,?5,1,0)", .{ command, session.slice(), last_command + index, message_count, index });
            }
            const counter = TwinRounds.start(&storage);
            const full = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 8 * 1024 * 1024, .full);
            const taken = counter.taken();
            std.testing.allocator.free(full);
            return taken;
        }
    }.run);
}
