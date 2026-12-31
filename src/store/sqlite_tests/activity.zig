const shared_fixtures = @import("../sqlite_tests.zig");
const tests = @import("../tests.zig");
const std = @import("std");
const testing_live = @import("../testing_live.zig");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const content_domain = @import("../domain/content.zig");
const reads_domain = @import("../domain/reads.zig");
const report_domain = @import("../domain/report.zig");
const sqlite = @import("../sqlite.zig");
const store_testing = @import("../testing.zig");
const c = sqlite.c;
const ContentReader = content_domain.ContentReader;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCall = tests.TestingCall;
const completeSessionStop = tests.completeSessionStop;
const configureTestSessionAsk = tests.configureTestSessionAsk;
const settleCallsForTesting = tests.settleCallsForTesting;
const settleTwoActionsForTesting = tests.settleTwoActionsForTesting;
const testingSessionList = tests.testingSessionList;
const testingSessionReport = tests.testingSessionReport;
const testingSessionReportWithProfile = tests.testingSessionReportWithProfile;
const testingStore = store_testing.testingSqliteStore;
const TestingSteps = shared_fixtures.TestingSteps;
const busyStatements = shared_fixtures.busyStatements;

test "unpositioned-input reads take the same steps however long a Session's history and retries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");

    const readers = [_][:0]const u8{ reads_domain.activity_sequence_guard.sql, report_domain.Messages.FirstRead.sql };
    var steps: [2][readers.len]i32 = undefined;
    for ([_]usize{ 10, 10_000 }, &steps) |history, *costs| {
        try store_testing.sqlite_only.exec(&storage, "DELETE FROM admission; DELETE FROM command WHERE session_ref IS NOT NULL; DELETE FROM turn", .{});
        const insert = try std.testing.allocator.printSentinel(
            "WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "INSERT INTO admission(admission_id,session_ref,command_key,turn_id,content_id,admission_position,admitted_at,source_kind) " ++
                "SELECT value,'h1st0r',printf('history-%d',value),value,1,3*value,1,1 FROM sequence; " ++
                "WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_position,outcome_at) " ++
                "SELECT value,'h1st0r',value,value,value,'failed',3*value+1,1 FROM sequence; " ++
                "WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,session_ref,selected_turn_id,admission_cutoff,action_cutoff,stop_position,stopped_at,parent_caused) " ++
                "SELECT printf('stop-%d',value),3,'h1st0r',zeroblob(32),1,'',0,0,1000000+value,'h1st0r',value,value,0,3*value+2,1,0 FROM sequence; " ++
                "WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "INSERT INTO admission(admission_id,session_ref,command_key,retry_turn_id,admitted_at) " ++
                "SELECT 1000000+value,'h1st0r',printf('retry-%d',value),value,1 FROM sequence",
            .{history},
            0,
        );
        defer std.testing.allocator.free(insert);
        try sqlite.exec(storage.sqliteDatabase(), insert);
        for (readers, costs) |reader, *cost| cost.* = try unpositionedSteps(&storage, reader, c.SQLITE_DONE);
    }
    try std.testing.expectEqual(steps[0], steps[1]);

    try store_testing.sqlite_only.exec(&storage, "INSERT INTO admission(admission_id,session_ref,command_key,turn_id,content_id,admitted_at,source_kind) VALUES(2000000,'h1st0r','pending',1,1,1,4)", .{});
    for (readers) |reader| _ = try unpositionedSteps(&storage, reader, c.SQLITE_ROW);
    try store_testing.sqlite_only.exec(&storage, "DELETE FROM admission; DELETE FROM command WHERE session_ref IS NOT NULL; DELETE FROM turn", .{});
    for (readers) |reader| _ = try unpositionedSteps(&storage, reader, c.SQLITE_DONE);
}

fn unpositionedSteps(storage: *Store, reader: [:0]const u8, expected: c_int) !i32 {
    const statement = try sqlite.prepare(storage.sqliteDatabase(), reader);
    defer _ = c.sqlite3_finalize(statement);
    try sqlite.bindText(statement, 1, "h1st0r");
    try std.testing.expectEqual(expected, c.sqlite3_step(statement));
    return c.sqlite3_stmt_status(statement, c.SQLITE_STMTSTATUS_VM_STEP, 0);
}

test "public proposal structural corruption reads the activity page as a damaged Session" {
    const faults = [_][:0]const u8{
        "UPDATE content SET private=1,payload=zeroblob(byte_length) WHERE content_id=(SELECT arguments_content_id FROM model_output_item WHERE call_ordinal=0)",
        "UPDATE model_output_item SET " ++ store_testing.unwritten_call_set ++ " WHERE call_ordinal=0",
        "UPDATE turn SET session_ref='f0re1g'",
        "UPDATE model_output_item SET name_content_id=(SELECT call_id_content_id FROM model_output_item WHERE call_ordinal=1) WHERE call_ordinal=0",
        "UPDATE content SET digest=zeroblob(32) WHERE content_id=(SELECT arguments_content_id FROM model_output_item WHERE call_ordinal=0)",
    };
    for (faults) |fault| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "config");
        try submitTestMessage(&storage, &tmp, "input", "message", session.slice(), "run tools");
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const calls = [_]TestingCall{
            .{ .item_id = "original", .name = "unknown", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            .{ .item_id = "replacement", .name = "unknown", .encoded_call_id = "sibling", .decoded_call_id = "sibling", .encoded_arguments = "{}", .decoded_arguments = "{}" },
        };
        try settleCallsForTesting(&storage, &tmp, binding, "output", &calls);
        var request: protocol.ActivityPage = .{};
        try request.session.set(session.slice());
        const healthy = try store_core.activityPageForTesting(&storage, request);
        const call = for (healthy.items[0..healthy.count]) |item| {
            if (item.value == .call) break item.value.call;
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqual(binding.operation_id, call.operation);
        try std.testing.expectEqual(binding.turn_id, call.turn);
        try std.testing.expectEqual(@as(u64, 0), call.call_ordinal);
        try std.testing.expectEqualSlices(u8, &protocol.contentDigest("unknown"), &call.fields[0].?.digest);
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
        try sqlite.exec(storage.sqliteDatabase(), fault);
        try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_changes(storage.sqliteDatabase()));
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=ON");
        try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, request));
        try std.testing.expect(!storage.isFenced());
        try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, request));
        try std.testing.expectEqual(@as(usize, 0), busyStatements(storage.sqliteDatabase()));
        try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_get_autocommit(storage.sqliteDatabase()));
    }
}

test "public activity admission corruption reads page and content as a damaged Session independently" {
    const faults = [_][:0]const u8{
        "UPDATE admission SET admission_position=NULL WHERE command_key='message'",
        "UPDATE command SET target='f0re1g' WHERE command_key='message'",
        "DELETE FROM conversation_entry WHERE source_admission_id=(SELECT admission_id FROM admission WHERE command_key='message')",
    };
    for (faults) |fault| {
        for ([_]bool{ false, true }) |content_route| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testingStore(&storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "config");
            try submitTestMessage(&storage, &tmp, "input", "message", session.slice(), "input bytes");
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            const queued = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 1), queued.count);
            const item = queued.items[0];
            try std.testing.expectEqualStrings("message", item.value.admission.key.slice());
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest("input bytes"), &item.value.admission.content.value.text.digest);
            _ = (try storage.admitNextModelAttempt(.{})).?;
            try sqlite.exec(storage.sqliteDatabase(), fault);
            try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_changes(storage.sqliteDatabase()));
            request.position = item.position - 1;
            const result: anyerror!void = if (content_route)
                if (storage.openActivityContent(&.{ .session = request.session, .position = item.position })) |value| blk: {
                    var reader: ContentReader = undefined;
                    reader.open(value);
                    reader.close();
                    break :blk {};
                } else |err| err
            else if (store_core.activityPageForTesting(&storage, request)) |_| {} else |err| err;
            try std.testing.expectError(error.SessionDamaged, result);
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, request));
            try std.testing.expectEqual(@as(usize, 0), busyStatements(storage.sqliteDatabase()));
            try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_get_autocommit(storage.sqliteDatabase()));
        }
    }
}

test "the queued Messages cost the queue, not the history after a page's end" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
    var steps: [2][2]i32 = undefined;
    for ([_]usize{ 10, 10_000 }, &steps) |history, *cost| {
        try store_testing.sqlite_only.exec(&storage, "DELETE FROM admission; DELETE FROM command WHERE session_ref IS NOT NULL", .{});
        const insert = try std.testing.allocator.printSentinel(
            "WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,source_kind) " ++
                "SELECT value,'qu3u3d',printf('queued-%d',value),1,2*value,1,1 FROM sequence; " ++
                "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,session_ref,selected_turn_id,admission_cutoff,action_cutoff,stop_position,stopped_at,parent_caused) VALUES('stop',3,'qu3u3d',zeroblob(32),1,'',0,0,1000000,'qu3u3d',NULL,{0}-1,0,2*{0}+1,1,0)",
            .{history},
            0,
        );
        defer std.testing.allocator.free(insert);
        try sqlite.exec(storage.sqliteDatabase(), insert);
        const statement = try store_testing.engineOf(storage.testingLane()).sqlite.cachedTyped(reads_domain.queued);
        for ([_]u64{ 2, 2 * history + 1 }, [_]u64{ 1, history }, cost) |end, newest, *probe| {
            _ = c.sqlite3_stmt_status(statement, c.SQLITE_STMTSTATUS_VM_STEP, 1);
            const entry = try store_core.enterFixture(storage.testingLane(), .none);
            defer entry.release();
            var access: reads_domain.ReadAccess = .open(&entry);
            defer access.deinit();
            var waiting: reads_domain.QueuedMessages = .{};
            access.readEach(reads_domain.queued, .{ .session = "qu3u3d", .position = end }, std.math.maxInt(u64), &waiting);
            try access.run();
            try std.testing.expectEqual(protocol.Queued{ .count = 1, .oldest_position = 2 * newest, .newest_admission = newest, .newest_position = 2 * newest }, waiting.queued);
            probe.* = c.sqlite3_stmt_status(statement, c.SQLITE_STMTSTATUS_VM_STEP, 0);
        }
    }
    try std.testing.expectEqual(steps[0], steps[1]);
}

test "a saved tool label reads as one line on every route, and only invalid UTF-8 reads as a damaged Session" {
    const invalid = [_]struct { sql: []const u8, words: ?[]const u8 }{
        .{ .sql = "' '", .words = "Tool call" },
        .{ .sql = "'Read' || char(10) || 'files'", .words = "Read files" },
        .{ .sql = "char(160)", .words = "Tool call" },
        .{ .sql = "'Read' || char(8232) || 'files'", .words = "Read files" },
        .{ .sql = "'  Read   files  '", .words = "Read files" },
        .{ .sql = "CAST(X'80' AS TEXT)", .words = null },
    };
    for (invalid) |description| {
        for ([_]enum { current, full, live_activity, settled_activity }{ .current, .full, .live_activity, .settled_activity }) |route| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testingStore(&storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "label-config");
            try submitTestMessage(&storage, &tmp, "label-input", "label-input", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, binding, "label-calls");
            var request: protocol.ActivityPage = .{};
            try request.session.set(session.slice());
            request.direction = .backward;
            const healthy = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(u64, 2), healthy.aggregates.?.call_activity.total);
            try std.testing.expectEqualStrings("Run first command", healthy.aggregates.?.call_activity.entries[0].presentation.line.?.words.slice());
            if (route == .settled_activity) {
                var stop = try completeSessionStop("label-stop", session.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                var rows = request;
                rows.kinds = .initMany(&.{ .user, .assistant, .tool_result, .hosted_call });
                try std.testing.expectEqual(@as(usize, 3), (try store_core.activityPageForTesting(&storage, rows)).count);
            }
            var sql: [256]u8 = undefined;
            try sqlite.exec(storage.sqliteDatabase(), try std.fmt.bufPrintSentinel(&sql, "UPDATE model_output_item SET call_label={s} WHERE call_ordinal=0", .{description.sql}, 0));
            try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_changes(storage.sqliteDatabase()));
            const result: anyerror!void = switch (route) {
                .current, .full => if (testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, if (route == .full) .full else .current)) |bytes| blk: {
                    std.testing.allocator.free(bytes);
                    break :blk {};
                } else |err| err,
                .live_activity, .settled_activity => if (store_core.activityPageForTesting(&storage, request)) |page| blk: {
                    if (route == .live_activity) if (description.words) |words| try std.testing.expectEqualStrings(words, page.aggregates.?.call_activity.entries[0].presentation.line.?.words.slice());
                    if (description.words) |words| for (page.items[0..page.count]) |item| switch (item.value) {
                        .call => |call| if (call.call_ordinal == 0) try std.testing.expectEqualStrings(words, call.description.?.slice()),
                        .approval_requested => |asked| if (asked.call_ordinal == 0) try std.testing.expectEqualStrings(words, asked.description.?.slice()),
                        else => {},
                    };
                    break :blk {};
                } else |err| err,
            };
            if (description.words == null) {
                try std.testing.expectError(error.SessionDamaged, result);
                try std.testing.expect(!storage.isFenced());
                try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, request));
            } else {
                try result;
                try std.testing.expect(!storage.isFenced());
            }
            try std.testing.expectEqual(@as(usize, 0), busyStatements(storage.sqliteDatabase()));
            try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_get_autocommit(storage.sqliteDatabase()));
        }
    }
}

test "TPR-3 a saved Session Label reads as one tidy line on every route that shows it and never fences" {
    const cases = [_]struct { sql: []const u8, shown: ?[]const u8 }{
        .{ .sql = "'two'||char(10)||'lines'", .shown = "two lines" },
        .{ .sql = "'  two   lines  '", .shown = "two lines" },
        .{ .sql = "'two'||char(8232)||'lines'", .shown = "two lines" },
        .{ .sql = "char(10)", .shown = null },
    };
    const Route = enum { list, report_current, report_full, outcome_peer };
    for (cases) |label| {
        for ([_]Route{ .list, .report_current, .report_full, .outcome_peer }) |route| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testingStore(&storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "label-route-config");
            const peer = try configureTestSession(&storage, "label-route-peer");
            try submitTestMessage(&storage, &tmp, "label-route-input", "label-route-input", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, binding, "label-route-calls");
            var sql: [320]u8 = undefined;
            try sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=ON");
            try sqlite.exec(storage.sqliteDatabase(), try std.fmt.bufPrintSentinel(&sql, "UPDATE session SET label={s} WHERE session_ref IN ('{s}','{s}')", .{ label.sql, session.slice(), peer.slice() }, 0));
            try sqlite.exec(storage.sqliteDatabase(), try std.fmt.bufPrintSentinel(&sql, "UPDATE session_revision SET label={s} WHERE session_ref='{s}'", .{ label.sql, session.slice() }, 0));
            try sqlite.exec(storage.sqliteDatabase(), try std.fmt.bufPrintSentinel(&sql, "UPDATE action_operation SET outcome_text='Messaged ',outcome_link_at=9,outcome_link_session='{s}',outcome_completion=1 WHERE call_ordinal=0", .{peer.slice()}, 0));
            try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_changes(storage.sqliteDatabase()));
            try sqlite.exec(storage.sqliteDatabase(), "PRAGMA ignore_check_constraints=OFF");
            switch (route) {
                .list => {
                    var used = std.atomic.Value(u64).init(0);
                    const bytes = try testingSessionList(&storage, &tmp, .{}, &used, 5);
                    defer std.testing.allocator.free(bytes);
                    try std.testing.expectEqual(label.shown != null, std.mem.indexOf(u8, bytes, "\"label\":\"") != null);
                    if (label.shown) |words| try std.testing.expect(std.mem.indexOf(u8, bytes, words) != null);
                },
                .report_current, .report_full => {
                    const bytes = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, if (route == .report_full) .full else .current);
                    defer std.testing.allocator.free(bytes);
                    if (label.shown) |words| try std.testing.expect(std.mem.indexOf(u8, bytes, words) != null);
                },
                .outcome_peer => {
                    var request: protocol.ActivityPage = .{};
                    try request.session.set(session.slice());
                    request.direction = .backward;
                    const page = try store_core.activityPageForTesting(&storage, request);
                    var linked: usize = 0;
                    for (page.aggregates.?.call_activity.entries[0..@intCast(page.aggregates.?.call_activity.total)]) |entry| if (entry.presentation.line.?.link) |link| {
                        linked += 1;
                        try std.testing.expectEqualStrings(label.shown orelse "", link.peer.label.slice());
                    };
                    try std.testing.expectEqual(@as(usize, 1), linked);
                },
            }
            try std.testing.expect(!storage.isFenced());
        }
    }
}

test "an Activity page costs the same steps after 32 or 10,000 earlier rows" {
    var steps: [2][2]i64 = undefined;
    for ([_]usize{ 32, 10_000 }, &steps) |history, *cost| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "cost-config");
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
        const insert = try std.testing.allocator.printSentinel(
            "CREATE TEMP TABLE history AS WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "SELECT value,next_position+4*(value-1) AS position,instructions_content_id AS content FROM sequence,session_revision JOIN session_state USING(session_ref); " ++
                "INSERT INTO admission(admission_id,session_ref,command_key,turn_id,content_id,admission_position,admitted_at,source_kind) " ++
                "SELECT value,'{1s}',printf('history-%d',value),value,content,position,1,1 FROM history; " ++
                "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,attempt_ordinal,resolution_code,resolved_at,tool_set_id,context_window) " ++
                "SELECT value,value,'{1s}',1,value,position,0,1,'tool_proposals',1,(SELECT coalesce(loaded_tool_set_id,tool_set_id) FROM session_revision WHERE session_ref='{1s}' ORDER BY revision DESC LIMIT 1),0 FROM history; " ++
                "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,attempt_ordinal,item_id_digest,extras_content_id," ++
                "call_ordinal,name_content_id,call_id_content_id,arguments_content_id,field_metadata,rejection_code,rejection_content_id,acceptance_position) " ++
                "SELECT value,0,'{1s}',position+1,3,1,zeroblob(32),content,0,content,content,content,zeroblob(120),'unknown_tool',content,position+2 FROM history; " ++
                "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_position,outcome_at) " ++
                "SELECT value,'{1s}',value,value,value,'completed',position+3,1 FROM history; " ++
                "UPDATE session_state SET next_position=next_position+4*{0}; DROP TABLE history",
            .{ history, session.slice() },
            0,
        );
        defer std.testing.allocator.free(insert);
        try sqlite.exec(storage.sqliteDatabase(), insert);
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=ON");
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

        var opening: protocol.ActivityPage = .{ .direction = .backward };
        try opening.session.set(session.slice());
        cost[0] = try activityPageSteps(&storage, opening);
        const page = try store_core.activityPageForTesting(&storage, opening);
        try std.testing.expect(page.more);
        var forward: protocol.ActivityPage = .{ .end = page.end, .position = tail - 1 };
        try forward.session.set(session.slice());
        cost[1] = try activityPageSteps(&storage, forward);
        const later = try store_core.activityPageForTesting(&storage, forward);
        try std.testing.expect(later.more);
        try std.testing.expectEqual(tail, later.items[0].position);
    }
    try std.testing.expectEqual(steps[0], steps[1]);
}

test "a one-row page of a person's Messages costs the same steps after 10 or 10,000 received ones" {
    var steps: [2]i64 = undefined;
    for ([_]usize{ 10, 10_000 }, &steps) |history, *cost| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "recall-config");
        const peer = try configureTestSession(&storage, "recall-peer");
        try submitTestMessage(&storage, &tmp, "recall-first", "first", session.slice(), "first");
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
        const insert = try std.testing.allocator.printSentinel(
            "CREATE TEMP TABLE history AS WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "SELECT value,next_position+value-1 AS position,instructions_content_id AS content FROM sequence,session_revision JOIN session_state USING(session_ref) WHERE session_ref='{1s}'; " ++
                "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,sender_session_ref,source_kind) " ++
                "SELECT 1000+value,'{1s}',printf('received-%d',value),content,position,1,'{2s}',2 FROM history; " ++
                "UPDATE session_state SET next_position=next_position+{0} WHERE session_ref='{1s}'; DROP TABLE history",
            .{ history, session.slice(), peer.slice() },
            0,
        );
        defer std.testing.allocator.free(insert);
        try sqlite.exec(storage.sqliteDatabase(), insert);
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=ON");
        try store_testing.reloadIdentities(&storage);
        var request: protocol.ActivityPage = .{ .direction = .backward, .kinds = .initOne(.admission), .limit = 1 };
        try request.session.set(session.slice());
        cost.* = try activityPageSteps(&storage, request);
        const page = try store_core.activityPageForTesting(&storage, request);
        try std.testing.expect(page.count == 1 and page.items[0].value == .admission and !page.more);
    }
    try std.testing.expectEqual(steps[0], steps[1]);
}

test "a forward one-row page of a person's Messages costs the same steps past 10 or 10,000 tool groups" {
    var steps: [2]i64 = undefined;
    for ([_]usize{ 10, 10_000 }, &steps) |history, *cost| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "forward-config");
        try submitTestMessage(&storage, &tmp, "forward-first", "first", session.slice(), "first");
        try submitTestMessage(&storage, &tmp, "forward-second", "second", session.slice(), "second");
        const first = try store_testing.sqlite_only.queryU64(&storage, "SELECT min(admission_position) FROM admission", .{});
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
        const insert = try std.testing.allocator.printSentinel(
            "CREATE TEMP TABLE history AS WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "SELECT 1000+value AS value,next_position+3*(value-1) AS position,instructions_content_id AS content FROM sequence,session_revision JOIN session_state USING(session_ref) WHERE session_ref='{1s}'; " ++
                "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,attempt_ordinal,resolution_code,resolved_at,tool_set_id,context_window) " ++
                "SELECT value,value,'{1s}',1,value,position,0,1,'tool_proposals',1,(SELECT coalesce(loaded_tool_set_id,tool_set_id) FROM session_revision WHERE session_ref='{1s}' ORDER BY revision DESC LIMIT 1),0 FROM history; " ++
                "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,attempt_ordinal,item_id_digest,extras_content_id," ++
                "call_ordinal,name_content_id,call_id_content_id,arguments_content_id,field_metadata,rejection_code,rejection_content_id,acceptance_position) " ++
                "SELECT value,0,'{1s}',position,3,1,zeroblob(32),content,0,content,content,content,zeroblob(120),'unknown_tool',content,position+1 FROM history; " ++
                "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_position,outcome_at) " ++
                "SELECT value,'{1s}',value,value,value,'cancelled',position+2,1 FROM history; " ++
                "UPDATE session_state SET next_position=next_position+3*{0} WHERE session_ref='{1s}'; DROP TABLE history",
            .{ history, session.slice() },
            0,
        );
        defer std.testing.allocator.free(insert);
        try sqlite.exec(storage.sqliteDatabase(), insert);
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=ON");
        try store_testing.reloadIdentities(&storage);
        try submitTestMessage(&storage, &tmp, "forward-third", "third", session.slice(), "third");
        var request: protocol.ActivityPage = .{ .position = first, .kinds = .initOne(.admission), .limit = 1 };
        try request.session.set(session.slice());
        cost.* = try activityPageSteps(&storage, request);
        const page = try store_core.activityPageForTesting(&storage, request);
        try std.testing.expect(page.count == 1 and page.items[0].position > first and page.more);
        try std.testing.expect(page.aggregates == null);
    }
    try std.testing.expectEqual(steps[0], steps[1]);
}

test "a one-row page of a person's Messages costs the same steps past 100 or 10,000 waiting ones" {
    var steps: [2]i64 = undefined;
    for ([_]usize{ 100, 10_000 }, &steps) |history, *cost| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "waiting-config");
        const insert = try std.testing.allocator.printSentinel(
            "CREATE TEMP TABLE history AS WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "SELECT value,next_position+value-1 AS position,instructions_content_id AS content FROM sequence,session_revision JOIN session_state USING(session_ref) WHERE session_ref='{1s}'; " ++
                "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,source_kind) " ++
                "SELECT 1000+value,'{1s}',printf('waiting-%d',value),content,position,1,1 FROM history; " ++
                "UPDATE session_state SET next_position=next_position+{0} WHERE session_ref='{1s}'; DROP TABLE history",
            .{ history, session.slice() },
            0,
        );
        defer std.testing.allocator.free(insert);
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
        try sqlite.exec(storage.sqliteDatabase(), insert);
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=ON");
        try store_testing.reloadIdentities(&storage);
        try submitTestMessage(&storage, &tmp, "waiting-newest", "newest", session.slice(), "newest");
        var request: protocol.ActivityPage = .{ .direction = .backward, .kinds = .initOne(.admission), .limit = 1 };
        try request.session.set(session.slice());
        cost.* = try activityPageSteps(&storage, request);
        const page = try store_core.activityPageForTesting(&storage, request);
        try std.testing.expect(page.count == 1 and page.items[0].value.admission.state == .queued and page.more);
        try std.testing.expect(page.aggregates == null);
    }
    try std.testing.expectEqual(steps[0], steps[1]);
}

fn activityPageSteps(storage: *Store, request: protocol.ActivityPage) !i64 {
    var statement = c.sqlite3_next_stmt(storage.sqliteDatabase(), null);
    while (statement) |each| : (statement = c.sqlite3_next_stmt(storage.sqliteDatabase(), each))
        _ = c.sqlite3_stmt_status(each, c.SQLITE_STMTSTATUS_VM_STEP, 1);
    _ = try store_core.activityPageForTesting(storage, request);
    var total: i64 = 0;
    statement = c.sqlite3_next_stmt(storage.sqliteDatabase(), null);
    while (statement) |each| : (statement = c.sqlite3_next_stmt(storage.sqliteDatabase(), each))
        total += c.sqlite3_stmt_status(each, c.SQLITE_STMTSTATUS_VM_STEP, 0);
    return total;
}

test "activity judges every candidate Operation's tool outcomes, not only its kept calls" {
    for ([_]enum { one_operation, many_operations }{ .one_operation, .many_operations }) |shape| inline for (.{ "<", ">=" }) |side| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSessionAsk(&storage, "outcome-config");
        try submitTestMessage(&storage, &tmp, "outcome-input", "input", session.slice(), "propose");
        switch (shape) {
            .one_operation => {
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                var calls: [20]TestingCall = undefined;
                var ids: [20][16]u8 = undefined;
                for (&calls, &ids, 0..) |*call, *id_buffer, index| {
                    const id = try std.fmt.bufPrint(id_buffer, "outcome-{d}", .{index});
                    call.* = .{
                        .item_id = id,
                        .name = "shell",
                        .encoded_call_id = id,
                        .decoded_call_id = id,
                        .encoded_arguments = "{\\\"operation\\\":\\\"run\\\",\\\"id\\\":\\\"0123456789abcdef0123456789abcdef\\\",\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
                        .decoded_arguments = "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}",
                    };
                }
                try settleCallsForTesting(&storage, &tmp, binding, "outcome-calls", &calls);
            },
            .many_operations => for (0..40) |index| {
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                var identity: [24]u8 = undefined;
                const id = try std.fmt.bufPrint(&identity, "ops-{d}", .{index});
                var prefix: [24]u8 = undefined;
                const calls = [_]TestingCall{.{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "", .decoded_arguments = "" }};
                try settleCallsForTesting(&storage, &tmp, binding, try std.fmt.bufPrint(&prefix, "ops-calls-{d}", .{index}), &calls);
            },
        }
        var request: protocol.ActivityPage = .{};
        try request.session.set(session.slice());
        const page = try store_core.activityPageForTesting(&storage, request);
        const call_activity = page.aggregates.?.call_activity;
        try std.testing.expectEqual(@min(@as(u64, protocol.CallActivity.max_entries), call_activity.total), @as(u64, call_activity.count));
        try std.testing.expect(call_activity.total > protocol.CallActivity.max_entries);
        if (shape == .many_operations) try std.testing.expect(page.aggregates.?.call_activity.total > 32);
        try store_testing.sqlite_only.exec(&storage, "UPDATE model_output_item SET field_metadata=zeroblob(120) WHERE (operation_id,item_ordinal)=" ++
            "(SELECT operation_id,item_ordinal FROM model_output_item WHERE (operation_id,call_ordinal)" ++ side ++ "(?1,?2) ORDER BY operation_id DESC,call_ordinal DESC LIMIT 1)", .{ call_activity.entries[0].operation, call_activity.entries[0].ordinal });
        try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_changes(storage.sqliteDatabase()));
        try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, request));
        try std.testing.expect(!storage.isFenced());
    };
}

test "activity carries the newest window of calls across many Operations, ascending" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSessionAsk(&storage, "newest-config");
    try submitTestMessage(&storage, &tmp, "newest-input", "input", session.slice(), "propose");
    var operations: [40]u64 = undefined;
    for (&operations, 0..) |*operation, index| {
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        operation.* = binding.operation_id;
        var identity: [24]u8 = undefined;
        const id = try std.fmt.bufPrint(&identity, "newest-{d}", .{index});
        var prefix: [24]u8 = undefined;
        const calls = [_]TestingCall{.{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "", .decoded_arguments = "" }};
        try settleCallsForTesting(&storage, &tmp, binding, try std.fmt.bufPrint(&prefix, "newest-calls-{d}", .{index}), &calls);
    }
    var request: protocol.ActivityPage = .{};
    try request.session.set(session.slice());
    const page = try store_core.activityPageForTesting(&storage, request);
    const call_activity = page.aggregates.?.call_activity;
    const awaiting = try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE acceptance_position>?1", .{page.aggregates.?.as_of});
    try std.testing.expectEqual(awaiting, call_activity.total);
    try std.testing.expect(call_activity.total > protocol.CallActivity.max_entries);
    try std.testing.expectEqual(@as(usize, protocol.CallActivity.max_entries), call_activity.count);
    const newest = operations.len - call_activity.count;
    for (call_activity.entries, 0..) |entry, index| {
        try std.testing.expectEqual(operations[newest + index], entry.operation);
        try std.testing.expectEqual(@as(u64, 0), entry.ordinal);
    }
}

test "the tool outcome rule counts an Operation's calls against its call items" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSessionAsk(&storage, "count-config");
    try submitTestMessage(&storage, &tmp, "count-input", "input", session.slice(), "propose");
    try settleTwoActionsForTesting(&storage, &tmp, (try storage.admitNextModelAttempt(.{})).?.permit.binding, "count-calls");
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
    try store_testing.sqlite_only.exec(&storage, "UPDATE model_output_item SET " ++ store_testing.unwritten_call_set ++ " WHERE call_ordinal=1", .{});
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=ON");
    try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_changes(storage.sqliteDatabase()));
    try std.testing.expectError(error.SessionDamaged, testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024));
    try std.testing.expect(!storage.isFenced());
}

test "the Current report reads an unauthorized Action proposed under bypass as a damaged Session" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSessionAsk(&storage, "unauthorized-config");
    var update: wire_request.ConfigureCommand = .{};
    try update.key.set("unauthorized-mode");
    try update.session.set(session.slice());
    update.configuration.permission_mode.state = .value;
    try update.configuration.permission_mode.value.set("bypass");
    try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
    try submitTestMessage(&storage, &tmp, "unauthorized-input", "input", session.slice(), "propose");
    try settleTwoActionsForTesting(&storage, &tmp, (try storage.admitNextModelAttempt(.{})).?.permit.binding, "unauthorized-calls");
    try store_testing.sqlite_only.exec(&storage, "UPDATE action_operation SET authorized=0,decided_at=NULL WHERE call_ordinal=1", .{});
    try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_changes(storage.sqliteDatabase()));
    try std.testing.expectError(error.SessionDamaged, testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024));
    try std.testing.expect(!storage.isFenced());
}

test "a page of approval requests costs the same however many calls ran without asking" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try tests.configureTestSessionAsk(&storage, "approval-steps-config");
    try submitTestMessage(&storage, &tmp, "approval-steps-input", "approval-steps-input", session.slice(), "propose");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try tests.settleTwoActionsForTesting(&storage, &tmp, binding, "approval-steps-calls");
    var request: protocol.ActivityPage = .{ .kinds = .initOne(.approval_requested) };
    try request.session.set(session.slice());
    const Page = struct {
        fn steps(store: *Store, page_request: protocol.ActivityPage) !u64 {
            _ = try store_core.activityPageForTesting(store, page_request);
            var counter: TestingSteps = .{};
            counter.begin(store.sqliteDatabase());
            defer counter.end(store.sqliteDatabase());
            const page = try store_core.activityPageForTesting(store, page_request);
            try std.testing.expectEqual(@as(usize, 2), page.count);
            return counter.steps;
        }
        fn addBypassed(store: *Store, ref: []const u8, comptime first: u64) !void {
            const sequence = std.fmt.comptimePrint("WITH RECURSIVE sequence(value) AS (VALUES({d}) UNION ALL SELECT value+1 FROM sequence WHERE value<{d}) ", .{ first, first + 999 });
            try store_testing.sqlite_only.withoutForeignKeys(store, sequence ++
                "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,phase,extras_content_id,hosted_action,call_failed) " ++
                "SELECT operation_id+value*1000,item_ordinal,session_ref,session_position+value*10+1000000,item_kind,message_content_id,attempt_ordinal,item_id_digest,phase,extras_content_id,hosted_action,call_failed " ++
                "FROM model_output_item CROSS JOIN sequence WHERE session_ref=?1 AND item_kind=3 AND operation_id<1000", .{ref});
            try store_testing.sqlite_only.withoutForeignKeys(store, sequence ++
                "INSERT INTO action_operation(action_id,parent_operation_id,call_ordinal,session_ref,tool_kind,permission_revision,authorized,decided_at) " ++
                "SELECT action_id+value*1000,parent_operation_id+value*1000,call_ordinal,session_ref,tool_kind,permission_revision,1,1 FROM action_operation CROSS JOIN sequence WHERE session_ref=?1 AND action_id<1000", .{ref});
        }
    };
    const few = try Page.steps(&storage, request);
    try Page.addBypassed(&storage, session.slice(), 1);
    const thousand = try Page.steps(&storage, request);
    try Page.addBypassed(&storage, session.slice(), 1001);
    try std.testing.expectEqual(@as(u64, 4002), try store_testing.sqliteQueryU64(storage.sqliteDatabase(), "SELECT count(*) FROM action_operation", .{}));
    const many = try Page.steps(&storage, request);
    if (thousand < few or thousand - few > 4 or many != thousand)
        std.debug.print("Approval page VM steps: few={d}, thousand={d}, two thousand={d}\n", .{ few, thousand, many });
    try std.testing.expect(thousand >= few and thousand - few <= 4);
    try std.testing.expectEqual(thousand, many);
}

test "a one-row page of a person's Messages costs the same steps after 10 or 10,000 background final inputs" {
    var steps: [2]i64 = undefined;
    for ([_]usize{ 10, 10_000 }, &steps) |history, *cost| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "recall-config");
        try submitTestMessage(&storage, &tmp, "recall-first", "first", session.slice(), "first");
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
        const insert = try std.testing.allocator.printSentinel(
            "CREATE TEMP TABLE history AS WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "SELECT value,next_position+value-1 AS position,instructions_content_id AS content FROM sequence,session_revision JOIN session_state USING(session_ref) WHERE session_ref='{1s}'; " ++
                "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,source_action_id,source_kind) " ++
                "SELECT 1000+value,'{1s}',printf('received-%d',value),content,position,1,1000+value,3 FROM history; " ++
                "UPDATE session_state SET next_position=next_position+{0} WHERE session_ref='{1s}'; DROP TABLE history",
            .{ history, session.slice() },
            0,
        );
        defer std.testing.allocator.free(insert);
        try sqlite.exec(storage.sqliteDatabase(), insert);
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=ON");
        try store_testing.reloadIdentities(&storage);
        var request: protocol.ActivityPage = .{ .direction = .backward, .kinds = .initOne(.admission), .limit = 1 };
        try request.session.set(session.slice());
        cost.* = try activityPageSteps(&storage, request);
        const page = try store_core.activityPageForTesting(&storage, request);
        try std.testing.expect(page.count == 1 and page.items[0].value == .admission and !page.more);
    }
    try std.testing.expectEqual(steps[0], steps[1]);
}

test "a long history of Action values does not increase one-row Activity page work" {
    var costs: [2][2]i64 = undefined;
    for ([_]usize{ 100, 10_000 }, &costs) |history, *directions| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try configureTestSession(&storage, "value-work");
        try submitTestMessage(&storage, &tmp, "seed", "seed", session.slice(), "published value");
        const insert = try std.testing.allocator.printSentinel(
            "CREATE TEMP TABLE value_history AS WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "SELECT value,next_position+2*value-2 AS position,instructions_content_id AS content FROM sequence,session_revision JOIN session_state USING(session_ref) WHERE session_ref='{1s}'; " ++
                "INSERT INTO action_operation(action_id,parent_operation_id,call_ordinal,session_ref,tool_kind,permission_revision,authorized,decided_at,background_content_id,background_position,background_at) SELECT 5000,1,1,'{1s}',1,1,1,1,instructions_content_id,1,1 FROM session_revision WHERE session_ref='{1s}' ORDER BY revision DESC LIMIT 1; " ++
                "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_position,outcome_at) VALUES(1,'{1s}',1001,1001,1,'cancelled',1,1); " ++
                "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,primary_content_id) " ++
                "SELECT printf('value-%d',value),2,'{1s}',zeroblob(32),1,'',0,0,(SELECT max(command_seq) FROM command)+value,content FROM value_history; " ++
                "INSERT INTO admission(admission_id,session_ref,command_key,turn_id,content_id,admission_position,admitted_at,source_kind) " ++
                "SELECT 1000+value,'{1s}',printf('value-%d',value),1,content,position,1,4 FROM value_history; " ++
                "INSERT INTO action_value(action_id,ordinal,handle,publication_key,content_id,admission_id,published_at) " ++
                "SELECT 5000,value,printf('%032x',value),printf('value-%d',value),content,1000+value,1 FROM value_history; " ++
                "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_kind,content_id,recorded_at) " ++
                "SELECT '{1s}',value,position+1,1,1,1000+value,4,content,1 FROM value_history; " ++
                "UPDATE session_state SET next_position=next_position+2*{0} WHERE session_ref='{1s}'; DROP TABLE value_history",
            .{ history, session.slice() },
            0,
        );
        defer std.testing.allocator.free(insert);
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
        try sqlite.exec(storage.sqliteDatabase(), insert);
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=ON");
        try store_testing.reloadIdentities(&storage);
        for ([_]@FieldType(protocol.ActivityPage, "direction"){ .forward, .backward }, directions) |direction, *cost| {
            const request: protocol.ActivityPage = .{ .session = session, .direction = direction, .kinds = .initMany(&.{ .received, .user }), .limit = 1 };
            const page = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 1), page.count);
            cost.* = try activityPageSteps(&storage, request);
        }
    }
    try std.testing.expectEqual(costs[0][0], costs[1][0]);
    try std.testing.expectEqual(costs[0][1], costs[1][1]);
}

test "Activity failure details bind each terminal attempt and omit malformed or stale facts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "failure-page");
    const evidence: @import("../../diagnostic.zig").Evidence = .{ .primary = .{ .cause = .{ .credential = .read }, .effect = .excluded } };
    const payload = evidence.encode();
    for ([_][]const u8{ "first", "second", "third" }, 0..) |name, index| {
        try submitTestMessage(&storage, &tmp, name, name, session.slice(), "timer");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try storage.settleModelAttemptFailure(model, .{ .uncorrelated = "provider_failure" }, .ordinary, .{});
        try store_testing.sqliteExec(storage.sqliteDatabase(), "DELETE FROM failure_fact WHERE owner_kind=1 AND owner_id=?1", .{model.operation_id});
        try store_testing.sqliteExec(storage.sqliteDatabase(), "INSERT INTO failure_fact(session_ref,session_created_seq,owner_kind,owner_id,occurrence,edge,observed_at,facts_v1) SELECT session_ref,created_seq+?1,1,?2,1,2,42,?3 FROM session", .{ @intFromBool(index == 2), model.operation_id, store_testing.Blob{ .bytes = if (index == 1) &@as([64]u8, @splat(0)) else &payload } });
    }
    const page = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.turn_ended) });
    try std.testing.expectEqual(3, page.count);
    for (page.items[0..page.count], 0..) |*item, index| {
        const ending = &item.value.turn_ended;
        try std.testing.expect(!ending.timer_update and ending.chatgpt);
        try std.testing.expectEqualStrings("provider_failure", ending.code.slice());
        if (index == 0) {
            const detail = ending.diagnostic.?;
            try std.testing.expectEqual(ending.operation, detail.subject.model.operation);
            try std.testing.expectEqualDeep(evidence, detail.evidence.?);
        } else try std.testing.expect(ending.diagnostic == null);
    }
}

test "Activity failure details prove a sole timer publication and exclude mixed input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var config = try store_testing.completeConfiguration("timer-page", "", "model-a");
    config.configuration.tools = try .of(&.{"timer"});
    const session = (try storage.configure(&config, .{})).accepted.session;
    try submitTestMessage(&storage, &tmp, "timer-start", "timer-start", session.slice(), "Start");
    const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const arguments = "{\"interval_minutes\":1,\"message\":\"Reminder\"}";
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments, .{});
    defer std.testing.allocator.free(encoded);
    try settleCallsForTesting(&storage, &tmp, first, "timer-calls", &.{.{ .item_id = "timer-item", .name = "timer", .encoded_call_id = "timer-call", .decoded_call_id = "timer-call", .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = arguments }});
    const ready = (try storage.nextAction(.timer, .{ .free_credit = .one, .mcp_open = true })).?;
    var command: @import("../../command_input.zig").ActionBackgroundCommand = .{ .action_id = ready.action_id, .session = session };
    try command.key.set("background");
    try std.testing.expect(storage.backgroundAction(.{ .command = &command }, .{}) == .accepted);
    const background = (try storage.nextAction(.timer, .{ .free_credit = .one, .mcp_open = true })).?;
    const binding = (try storage.admitActionAttempt(background, 1234, .{})).?.permit.binding;
    var input: @import("../domain/action.zig").ActionExecutionInput = undefined;
    try storage.readActionExecutionInput(.timer, binding, &input);
    const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store_testing.settleItemsForTesting(&storage, &tmp, current, &.{"{\"type\":\"message\",\"id\":\"answer-item\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done.\"}]}"}, "Done.");
    for ([_][]const u8{ "tick-3", "tick-9", "tick-12" }, 0..) |key, index| {
        const handle = input.sender_handle.slice();
        try std.testing.expect(!(try testing_live.publishActionValue(&storage, handle, key, "Reminder")).accepted.replayed);
        try std.testing.expect((try testing_live.publishActionValue(&storage, handle, key, "Reminder")).accepted.replayed);
        if (index == 2) try submitTestMessage(&storage, &tmp, "mixed", "mixed", session.slice(), "Reminder");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try storage.settleModelAttemptFailure(model, .{ .uncorrelated = "provider_failure" }, .ordinary, .{});
    }
    const request: protocol.ActivityPage = .{ .session = session, .kinds = .initOne(.turn_ended), .direction = .backward };
    const page = try store_core.activityPageForTesting(&storage, request);
    try std.testing.expectEqual(4, page.count);
    try std.testing.expect(!page.items[0].value.turn_ended.timer_update and page.items[0].value.turn_ended.timer_source == null);
    for (page.items[1..3], [_]u64{ 2, 1 }) |*item, ordinal| {
        const ending = &item.value.turn_ended;
        try std.testing.expect(ending.timer_update);
        const source = ending.timer_source.?;
        try std.testing.expectEqual(ready.action_id, source.action_id);
        try std.testing.expectEqual(ordinal, source.ordinal);
        try std.testing.expectEqual(1, source.settings_revision);
    }
    try std.testing.expect(!page.items[3].value.turn_ended.timer_update);
    try sqlite.exec(storage.sqliteDatabase(), "DELETE FROM action_value WHERE ordinal=1");
    const missing = try store_core.activityPageForTesting(&storage, request);
    try std.testing.expect(!missing.items[2].value.turn_ended.timer_update and missing.items[2].value.turn_ended.timer_source == null);
}

test "Activity failure details select only the resolved action occurrence" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configureTestSession(&storage, "action-page");
    const id = try tests.proposeBash(&storage, &tmp, session.slice(), "{\"operation\":\"run\",\"id\":\"0123456789abcdef0123456789abcdef\",\"description\":\"Held tool\",\"cmd\":\"true\"}");
    const ready = (try storage.nextAction(.bash, .{ .free_credit = .one, .mcp_open = true })).?;
    try storage.resolveAction(ready, .spawn_failed, "no launch", .{});
    const evidence: @import("../../diagnostic.zig").Evidence = .{ .primary = .{ .cause = .{ .tool = .spawn }, .effect = .excluded } };
    const payload = evidence.encode();
    try store_testing.sqliteExec(storage.sqliteDatabase(), "INSERT OR REPLACE INTO failure_fact(session_ref,session_created_seq,owner_kind,owner_id,occurrence,edge,observed_at,facts_v1) SELECT session_ref,created_seq,2,?1,0,2,42,?2 FROM session", .{ id, store_testing.Blob{ .bytes = &payload } });
    const request: protocol.ActivityPage = .{ .session = session, .kinds = .initOne(.tool_result) };
    const page = try store_core.activityPageForTesting(&storage, request);
    try std.testing.expectEqual(1, page.count);
    const detail = page.items[0].value.tool_result.diagnostic.?;
    try std.testing.expectEqual(id, detail.subject.action.id);
    try std.testing.expectEqual(.unattempted, detail.subject.action.edge);
    try std.testing.expectEqualDeep(evidence, detail.evidence.?);
    const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const model_evidence: @import("../../diagnostic.zig").Evidence = .{ .primary = .{ .cause = .{ .credential = .read }, .effect = .excluded } };
    try storage.settleModelAttemptFailure(continuation, .{ .unanswered = .{ .code = "provider_failure", .report = .empty, .evidence = model_evidence } }, .ordinary, .{});
    const transition = @import("../transition.zig");
    transition.Delay.watch(transition.Run(reads_domain.ActivityQuery));
    defer _ = transition.Delay.stop();
    const mixed = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initMany(&.{ .turn_ended, .tool_result }) });
    try std.testing.expect(transition.Delay.stop() >= 15);
    try std.testing.expectEqual(2, mixed.count);
    try std.testing.expectEqualDeep(detail, mixed.items[0].value.tool_result.diagnostic.?);
    const model = mixed.items[1].value.turn_ended.diagnostic.?;
    try std.testing.expectEqual(continuation.operation_id, model.subject.model.operation);
    try std.testing.expectEqualDeep(model_evidence, model.evidence.?);

    try sqlite.exec(storage.sqliteDatabase(), "UPDATE failure_fact SET occurrence=1,edge=1 WHERE owner_kind=2");
    const stale = try store_core.activityPageForTesting(&storage, request);
    try std.testing.expect(stale.items[0].value.tool_result.diagnostic == null);
}

test "Activity failure details bind refused peer mail to the claimed attempt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try tests.configurePeerSender(&storage, "claimed-peer-page");
    const target = try configureTestSession(&storage, "importing-peer");
    const import = try storage.beginHistoryImport(target.slice(), .{ .system = "pi-durable", .version = "1.6.0", .id = "maps/conversation-1" }, 1, .{});
    try std.testing.expect(import == .begun);
    const binding = try tests.proposeMessageAgent(&storage, &tmp, session.slice(), target.slice(), "hello");
    try std.testing.expect(!try store_testing.sendMessage(&storage, binding, target.slice()));
    const page = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.tool_result) });
    try std.testing.expectEqual(1, page.count);
    const detail = page.items[0].value.tool_result.diagnostic orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(binding.action_id, detail.subject.action.id);
    try std.testing.expectEqual(1, detail.subject.action.occurrence);
    try std.testing.expectEqual(.attempted, detail.subject.action.edge);
}
