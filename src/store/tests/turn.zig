const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const store_testing = @import("../testing.zig");
const turn_domain = @import("../domain/turn.zig");
const old_store = @import("../old_store.zig");
const failure_report = @import("../../failure_report.zig");
const TurnOutcome = turn_domain.TurnOutcome;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const settleMessagesForTesting = shared_fixtures.settleMessagesForTesting;

test "each saved outcome names one feed ending" {
    const cases = .{
        .{ turn_domain.TurnOutcome{ .completed = 1 }, false, protocol.TurnEnding.done },
        .{ turn_domain.TurnOutcome{ .cancelled = {} }, true, protocol.TurnEnding.stopped },
        .{ turn_domain.TurnOutcome{ .cancelled = {} }, false, protocol.TurnEnding.interrupted },
        .{ turn_domain.TurnOutcome{ .retry_exhausted = {} }, false, protocol.TurnEnding.provider_unavailable },
        .{ turn_domain.TurnOutcome{ .resource_exceeded = {} }, false, protocol.TurnEnding.context_full },
        .{ turn_domain.TurnOutcome{ .failed = "provider_policy" }, false, protocol.TurnEnding.provider_refused },
        .{ turn_domain.TurnOutcome{ .failed = "provider_http_400" }, false, protocol.TurnEnding.provider_refused },
        .{ turn_domain.TurnOutcome{ .failed = "provider_quota" }, false, protocol.TurnEnding.out_of_quota },
        .{ turn_domain.TurnOutcome{ .failed = "provider_plan" }, false, protocol.TurnEnding.provider_refused },
        .{ turn_domain.TurnOutcome{ .failed = "provider_api_key_rejected" }, false, protocol.TurnEnding.provider_refused },
        .{ turn_domain.TurnOutcome{ .failed = "provider_tls_verification_failed" }, false, protocol.TurnEnding.provider_unavailable },
        .{ turn_domain.TurnOutcome{ .failed = "malformed_provider_output" }, true, protocol.TurnEnding.failed },
    };
    inline for (cases) |case| try std.testing.expectEqual(case[2], case[0].ending(case[1]));
}

test "while new Turns are held, waiting input joins only an open Turn" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const open = try configureTestSession(&storage, "held-open-config");
            try submitTestMessage(&storage, &tmp, "held-first", "held-first-key", open.slice(), "first");
            var timing: store_core.Faults.AdmissionTiming = undefined;
            const first = (try storage.admitModelAttempt(.message, .{ .admission_timing = &timing })).?.permit.binding;
            try std.testing.expect(timing.requested_ns <= timing.acquired_ns);
            try std.testing.expect(timing.acquired_ns <= timing.released_ns);
            try submitTestMessage(&storage, &tmp, "held-second", "held-second-key", open.slice(), "second");
            try settleMessagesForTesting(&storage, &tmp, first, 1, false, null);
            const idle = try configureTestSession(&storage, "held-idle-config");
            try submitTestMessage(&storage, &tmp, "held-new", "held-new-key", idle.slice(), "new");
            const joined = (try storage.admitModelAttempt(.open_turn_message, .{})).?.permit.binding;
            try std.testing.expectEqual(first.turn_id, joined.turn_id);
            try settleMessagesForTesting(&storage, &tmp, joined, 1, false, null);
            try std.testing.expect((try storage.admitModelAttempt(.open_turn_message, .{})) == null);
            const started = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try std.testing.expect(started.turn_id != first.turn_id);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "the final row is the answer phase selection picked, even when later text repeats it or it is blank" {
    try store_testing.forEachEngine(struct {
        fn run(store_case: *store_testing.Case) !void {
            const final_then_commentary = [_][]const u8{
                "{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"same\"}]}",
                "{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"phase\":\"commentary\",\"content\":[{\"type\":\"output_text\",\"text\":\"same\"}]}",
            };
            const blank = [_][]const u8{
                "{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"phase\":\"commentary\",\"content\":[{\"type\":\"output_text\",\"text\":\"working\"}]}",
                "{\"type\":\"message\",\"id\":\"m1\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"  \"}]}",
            };
            const Case = struct { items: []const []const u8, selected: u64, answer: []const u8 };
            for ([_]Case{
                .{ .items = &final_then_commentary, .selected = 0, .answer = "same" },
                .{ .items = &blank, .selected = 1, .answer = "" },
            }) |case| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(store_case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "selected-config");
                try submitTestMessage(&storage, &tmp, "selected-input", "selected-key", session.slice(), "answer");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try store_testing.settleSelectedItemsForTesting(&storage, &tmp, binding, case.items, case.selected, case.answer);
                var request: protocol.ActivityPage = .{};
                try request.session.set(session.slice());
                request.kinds = .initMany(&.{ .assistant, .turn_ended });
                const page = try store_core.activityPageForTesting(&storage, request);
                try std.testing.expectEqual(@as(usize, 3), page.count);
                try std.testing.expectEqual(protocol.TurnEnding.done, page.items[2].value.turn_ended.ending);
                for (page.items[0..2], 0..) |item, index| try std.testing.expectEqual(index == case.selected, item.value.assistant.final);
            }
        }
    }.run);
}

test "a done Turn marks its answer final once its ending is within the page" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |same_text| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "final-config");
                try submitTestMessage(&storage, &tmp, "final-input", "final-key", session.slice(), "answer");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleMessagesForTesting(&storage, &tmp, binding, 3, same_text, null);
                var request: protocol.ActivityPage = .{};
                try request.session.set(session.slice());
                request.kinds = .initMany(&.{ .assistant, .turn_ended });
                const page = try store_core.activityPageForTesting(&storage, request);
                try std.testing.expectEqual(@as(usize, 4), page.count);
                for (page.items[0..3], 0..) |item, index| try std.testing.expectEqual(index == 2, item.value.assistant.final);
                try std.testing.expectEqual(protocol.TurnEnding.done, page.items[3].value.turn_ended.ending);
                request.end = page.items[2].position;
                const earlier = try store_core.activityPageForTesting(&storage, request);
                try std.testing.expectEqual(@as(usize, 3), earlier.count);
                for (earlier.items[0..3]) |item| try std.testing.expect(!item.value.assistant.final);
            }
        }
    }.run);
}

test "a backward Activity read of the assistant kind with a limit of one is the newest answer, whatever follows it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |later_message| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "newest-config");
                try submitTestMessage(&storage, &tmp, "newest-input", "newest-key", session.slice(), "answer");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleMessagesForTesting(&storage, &tmp, binding, 3, false, null);
                if (later_message) try submitTestMessage(&storage, &tmp, "later-input", "later-key", session.slice(), "a later message");
                var request: protocol.ActivityPage = .{};
                try request.session.set(session.slice());
                request.kinds = .initOne(.assistant);
                const all = try store_core.activityPageForTesting(&storage, request);
                try std.testing.expectEqual(@as(usize, 3), all.count);
                request.direction = .backward;
                request.limit = 1;
                const newest = try store_core.activityPageForTesting(&storage, request);
                try std.testing.expectEqual(@as(usize, 1), newest.count);
                try std.testing.expectEqual(all.items[2].position, newest.items[0].position);
                try std.testing.expectEqual(all.items[2].ordinal, newest.items[0].ordinal);
                try std.testing.expectEqualDeep(all.items[2].value.assistant.content, newest.items[0].value.assistant.content);
            }
        }
    }.run);
}

test "saved Turn outcomes read back as the outcome that closed the Turn" {
    const Saved = struct { code: []const u8, content_id: ?i64, tag: TurnOutcome.Tag };
    const saved = [_]Saved{
        .{ .code = "completed", .content_id = 7, .tag = .completed },
        .{ .code = "cancelled", .content_id = null, .tag = .cancelled },
        .{ .code = "retry_exhausted", .content_id = null, .tag = .retry_exhausted },
        .{ .code = "ResourceExceeded", .content_id = null, .tag = .resource_exceeded },
        .{ .code = "provider_http_401", .content_id = null, .tag = .failed },
    };
    for (saved) |row| {
        const outcome = try TurnOutcome.decode(row.code, row.content_id);
        try std.testing.expectEqual(row.tag, std.meta.activeTag(outcome));
        try std.testing.expectEqualStrings(row.code, outcome.code());
        try std.testing.expectEqual(row.content_id, outcome.content());
    }
    try std.testing.expectEqual(@as(i64, 7), (try TurnOutcome.decode("completed", 7)).completed);
    try std.testing.expectError(error.CorruptStore, TurnOutcome.decode("completed", null));
    try std.testing.expectError(error.CorruptStore, TurnOutcome.decode("", null));
    for ([_][]const u8{ "cancelled", "retry_exhausted", "ResourceExceeded", "provider_policy" }) |code| {
        try std.testing.expectError(error.CorruptStore, TurnOutcome.decode(code, 7));
    }
}

fn failureLines98() old_store.Start {
    return .{ .format = 98, .sql = .{ .per_engine = .{
        .sqlite = "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(200,X'0000000000000000000000000000000000000000000000000000000000000000',30,0,X'70726f76696465725f687474705f3430303a206261642072657175657374'),(201,X'0000000000000000000000000000000000000000000000000000000000000000',31,0,X'70726f76696465725f687474705f3430303a207472756e6361746564e280a6'),(202,X'0000000000000000000000000000000000000000000000000000000000000000',3,0,X'e280a6');" ++
            "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at,continuation_operation_id) VALUES(3,'d8mv7p',1,1,1,'provider_http_400',200,20,1793781720,NULL),(4,'d8mv7p',1,1,1,'retry_exhausted',201,21,1793781720,NULL),(5,'d8mv7p',1,1,1,'ResourceExceeded',202,22,1793781720,NULL),(6,'d8mv7p',1,1,1,'retry_exhausted',NULL,23,1793781720,NULL),(7,'d8mv7p',1,1,1,'cancelled',NULL,24,1793781720,NULL);",
        .mysql = "INSERT INTO content(content_id,digest,byte_length,private) VALUES(200,X'0000000000000000000000000000000000000000000000000000000000000000',30,0),(201,X'0000000000000000000000000000000000000000000000000000000000000000',31,0),(202,X'0000000000000000000000000000000000000000000000000000000000000000',3,0);" ++
            "INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(200,0,X'70726f76696465725f687474705f3430303a206261642072657175657374'),(201,0,X'70726f76696465725f687474705f3430303a207472756e6361746564e280a6'),(202,0,X'e280a6');" ++
            "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at,continuation_operation_id) VALUES(3,'d8mv7p',1,1,1,'provider_http_400',200,20,1793781720,NULL),(4,'d8mv7p',1,1,1,'retry_exhausted',201,21,1793781720,NULL),(5,'d8mv7p',1,1,1,'ResourceExceeded',202,22,1793781720,NULL),(6,'d8mv7p',1,1,1,'retry_exhausted',NULL,23,1793781720,NULL),(7,'d8mv7p',1,1,1,'cancelled',NULL,24,1793781720,NULL);",
    } } };
}

test "INS-22 the step to format 99 moves a saved failure line into the message, takes its cut mark into the flag and drops the content link" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const start = comptime failureLines98();
            try old_store.openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            const rows = [_]struct { turn: u64, message: []const u8 = "", cut: bool = false }{
                .{ .turn = 1 },
                .{ .turn = 3, .message = "provider_http_400: bad request" },
                .{ .turn = 4, .message = "provider_http_400: truncated", .cut = true },
                .{ .turn = 5, .message = "…" },
                .{ .turn = 6 },
                .{ .turn = 7 },
            };
            try store_testing.exec(&storage, "UPDATE session_state SET next_position=101 WHERE session_ref='d8mv7p'", .{});
            var request: protocol.ActivityPage = .{ .kinds = .initOne(.turn_ended) };
            try request.session.set("d8mv7p");
            const page = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(rows.len, page.count);
            for (page.items[0..page.count]) |item| {
                const ended = item.value.turn_ended;
                const row = for (rows) |row| {
                    if (row.turn == ended.turn) break row;
                } else return error.TestUnexpectedResult;
                try std.testing.expectEqualStrings("", ended.report.code.text.slice());
                try std.testing.expectEqualStrings(row.message, ended.report.message.text.slice());
                try std.testing.expectEqual([2]bool{ false, row.cut }, [2]bool{ ended.report.code.cut, ended.report.message.cut });
            }
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE outcome_content_id IS NOT NULL", .{}));
            try std.testing.expectEqual(@as(u64, 5), try store_testing.queryU64(&storage, "SELECT outcome_content_id FROM turn WHERE turn_id=1", .{}));
        }
    }.run);
}

fn repeat(comptime unit: []const u8, comptime count: usize) *const [unit.len * count]u8 {
    const filled = comptime blk: {
        var out: [unit.len * count]u8 = undefined;
        for (0..count) |index| @memcpy(out[index * unit.len ..][0..unit.len], unit);
        break :blk out;
    };
    return &filled;
}

fn readReport(code: []const u8, message: []const u8) failure_report.Report {
    var report: failure_report.Report = .{};
    for ([_]*failure_report.Part{ &report.code, &report.message }, [_][]const u8{ code, message }) |part, bytes| {
        _ = part.append(bytes);
        part.finish();
    }
    return report;
}

test "INS-22 a Turn keeps a provider failure as its code and message with their cut flags, over every pair of parts" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parts = [_][]const u8{ "", "c", repeat("x", 256), repeat("x", 300), "x" ++ repeat("é", 200), "a\nb\x7f" };
            var index: usize = 0;
            for (parts) |code| for (parts) |message| {
                var key: [32]u8 = undefined;
                const session = try configureTestSession(&storage, try std.fmt.bufPrint(&key, "report-config-{d}", .{index}));
                const input = try std.fmt.bufPrint(&key, "report-input-{d}", .{index});
                try submitTestMessage(&storage, &tmp, input, input, session.slice(), "work");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const report = readReport(code, message);
                try storage.settleModelAttemptFailure(binding, .{ .correlated = .{ .code = "provider_http_400", .request_id = .{}, .report = report } }, .ordinary, .{});
                const request: protocol.ActivityPage = .{ .session = session, .kinds = .initOne(.turn_ended) };
                const page = try store_core.activityPageForTesting(&storage, request);
                try std.testing.expectEqual(@as(usize, 1), page.count);
                const ended = page.items[0].value.turn_ended;
                try std.testing.expect(ended.content == null);
                try std.testing.expectEqualStrings("provider_http_400", ended.code.slice());
                try std.testing.expectEqualStrings(report.code.text.slice(), ended.report.code.text.slice());
                try std.testing.expectEqualStrings(report.message.text.slice(), ended.report.message.text.slice());
                try std.testing.expectEqual(report.code.cut, ended.report.code.cut);
                try std.testing.expectEqual(report.message.cut, ended.report.message.cut);
                try std.testing.expectEqual(report.isEmpty(), ended.report.isEmpty());
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE session_ref=?1 AND outcome_content_id IS NOT NULL", .{session.slice()}));
                index += 1;
            };
        }
    }.run);
}

test "the step to format 188 carries each saved failure report whole, and a damaged one stays damaged" {
    try store_testing.forEachEngine(struct {
        const Case = struct { code: []const u8 = "", message: []const u8 = "", cuts: [2]bool = .{ false, false } };
        const cases = [_]Case{
            .{ .code = "invalid_api_key" },
            .{ .message = "say \"no\" é" },
            .{ .code = "bad", .message = "cut here", .cuts = .{ true, true } },
            .{ .code = "bad", .message = "cut here", .cuts = .{ false, true } },
        };

        fn columns(comptime prefix: []const u8, comptime saved: Case, comptime cut: ?u8) []const u8 {
            const text = struct {
                fn literal(comptime bytes: []const u8) []const u8 {
                    return if (bytes.len == 0) "NULL" else "'" ++ bytes ++ "'";
                }
            };
            return std.fmt.comptimePrint("{0s}_code={1s},{0s}_message={2s},{0s}_code_cut={3d},{0s}_message_cut={4d}", .{ prefix, text.literal(saved.code), text.literal(saved.message), cut orelse @intFromBool(saved.cuts[0]), @intFromBool(saved.cuts[1]) });
        }

        fn start(comptime saved: Case, comptime cut: ?u8) old_store.Start {
            @setEvalBranchQuota(100_000);
            return .{ .format = 187, .sql = .neutral("UPDATE turn SET outcome_code='provider_http_400',outcome_content_id=NULL," ++ columns("outcome_report", saved, cut) ++ " WHERE turn_id=1;" ++
                "UPDATE model_call SET " ++ columns("refusal_report", saved, cut) ++ " WHERE operation_id=1;" ++
                "UPDATE session_revision SET refused_operation_id=1,refused_position=100,refused_at=1793781801 WHERE session_ref='d8mv7p' AND revision=1;" ++
                "UPDATE session_state SET next_position=101 WHERE session_ref='d8mv7p'") };
        }

        fn run(case: *store_testing.Case) !void {
            inline for (cases) |saved| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                const from = comptime start(saved, null);
                try old_store.openAt(case, &storage, &tmp, std.testing.io, &from);
                defer storage.close() catch unreachable;
                var request: protocol.ActivityPage = .{ .kinds = .initMany(&.{ .turn_ended, .session_changed }) };
                try request.session.set("d8mv7p");
                const page = try store_core.activityPageForTesting(&storage, request);
                var seen: usize = 0;
                for (page.items[0..page.count]) |item| {
                    const report = switch (item.value) {
                        .turn_ended => |ended| ended.report,
                        .session_changed => |change| if (change.field == .reasoning_effort_refused) change.report else continue,
                        else => continue,
                    };
                    seen += 1;
                    try std.testing.expectEqualStrings(saved.code, report.code.text.slice());
                    try std.testing.expectEqualStrings(saved.message, report.message.text.slice());
                    try std.testing.expectEqual(saved.cuts, [2]bool{ report.code.cut, report.message.cut });
                }
                try std.testing.expectEqual(@as(usize, 2), seen);
            }
            if (case.engine == .sqlite) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const damaged = comptime start(cases[2], 2);
            try old_store.openAt(case, &storage, &tmp, std.testing.io, &damaged);
            defer storage.close() catch unreachable;
            for ([_]protocol.ActivityPage{ .{ .kinds = .initOne(.turn_ended) }, .{ .kinds = .initOne(.session_changed) } }) |kinds| {
                var request = kinds;
                try request.session.set("d8mv7p");
                try std.testing.expect(std.meta.isError(store_core.activityPageForTesting(&storage, request)));
            }
        }
    }.run);
}
