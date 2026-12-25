const shared_fixtures = @import("../sqlite_tests.zig");
const tests = @import("../tests.zig");
const std = @import("std");
const wire_request = @import("../../wire_request.zig");
const protocol = @import("../../protocol.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const reads_domain = @import("../domain/reads.zig");
const report_domain = @import("../domain/report.zig");
const sqlite = @import("../sqlite.zig");
const store_testing = @import("../testing.zig");
const c = sqlite.c;
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const configureTestSessionAsk = tests.configureTestSessionAsk;
const denyForTesting = tests.denyForTesting;
const expectOneWork = tests.expectOneWork;
const settleTwoActionsForTesting = tests.settleTwoActionsForTesting;
const testingStore = store_testing.testingSqliteStore;
const statementWorkSince = shared_fixtures.statementWorkSince;

const reconcile_read = "SELECT k.id,s.session_ref,s.workspace_key,s.birth_id,s.parent_seq";

const DescendantHistory = enum { settled, queued, active };

fn expectDescendantHistoryCost(kind: DescendantHistory) !void {
    var costs: [2]i32 = undefined;
    for ([_]usize{ 10, 10_000 }, &costs) |history, *cost| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        const root = try configureTestSession(&storage, "descendant-cost-root");
        const child = try configureTestSession(&storage, "descendant-cost-child");
        try store_testing.attach(&storage, root.slice(), child.slice());
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
        const seed = try std.testing.allocator.printSentinel(
            "WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "INSERT INTO admission(admission_id,session_ref,command_key,content_id,admission_position,admitted_at,source_kind) " ++
                "SELECT value,'{1s}',printf('excluded-%d',value),1,value+1,1,1 FROM sequence; " ++
                "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,session_ref,selected_turn_id,admission_cutoff,action_cutoff,stop_position,stopped_at,parent_caused) VALUES('history-stop',3,'{1s}',zeroblob(32),1,'',0,0,1000000,'{1s}',NULL,{0},0,{0}+2,1,0); " ++
                "UPDATE session_state SET next_position={0}+3 WHERE session_ref='{1s}'",
            .{ history, child.slice() },
            0,
        );
        defer std.testing.allocator.free(seed);
        try sqlite.exec(storage.sqliteDatabase(), seed);
        try storage.close();
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var expected_since: ?u64 = null;
        if (kind != .settled) {
            try submitTestMessage(&storage, &tmp, "descendant-eligible-file", "descendant-eligible", child.slice(), "live work");
            try submitTestMessage(&storage, &tmp, "descendant-later-file", "descendant-later", child.slice(), "later input");
            try store_testing.exec(&storage, "UPDATE admission SET admitted_at=17 WHERE command_key='descendant-eligible'", .{});
            try store_testing.exec(&storage, "UPDATE admission SET admitted_at=9 WHERE command_key='descendant-later'", .{});
            expected_since = if (kind == .active) 17 else 9;
            if (kind == .active) try std.testing.expect(try storage.admitNextModelAttempt(.{}) != null);
            try tests.refreshFrontierForTesting(&storage, child.slice());
            try store_testing.drainPeerMail(&storage);
        }
        for (0..2) |pass| {
            _ = statementWorkSince(storage.sqliteDatabase());
            const entry = try store_core.enterUnnamed(storage.testingLane(), .none);
            defer entry.release();
            var a: reads_domain.ReadAccess = .open(&entry);
            defer a.deinit();
            var works = [_]report_domain.WorkRead{.{ .session = root.slice() }};
            try report_domain.readWorks(&a, &works);
            try std.testing.expectEqual(expected_since, works[0].inputs.owed_since);
            const work = try works[0].work(1, 1);
            try std.testing.expectEqualStrings(if (kind == .settled) "idle" else "working", @tagName(work.state));
            if (pass == 0) continue;
            var statement = c.sqlite3_next_stmt(storage.sqliteDatabase(), null);
            var measured = false;
            while (statement) |each| : (statement = c.sqlite3_next_stmt(storage.sqliteDatabase(), each)) {
                if (!std.mem.startsWith(u8, std.mem.span(c.sqlite3_sql(each)), "SELECT (SELECT obligation_since FROM session WHERE session_ref=")) continue;
                try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_stmt_status(each, c.SQLITE_STMTSTATUS_RUN, 0));
                cost.* = c.sqlite3_stmt_status(each, c.SQLITE_STMTSTATUS_VM_STEP, 0);
                measured = true;
            }
            try std.testing.expect(measured);
        }
    }
    std.debug.print("descendant {s}: excluded=10 {d} VM steps; excluded=10000 {d} VM steps\n", .{ @tagName(kind), costs[0], costs[1] });
    try std.testing.expectEqual(costs[0], costs[1]);
}

test "descendant work cost is flat in excluded history with no live work" {
    try expectDescendantHistoryCost(.settled);
}

test "descendant work cost is flat in excluded history with eligible queued Messages" {
    try expectDescendantHistoryCost(.queued);
}

test "descendant work cost is flat in excluded history with active Turns" {
    try expectDescendantHistoryCost(.active);
}

test "obligation frontier read cost is flat in finished children" {
    var costs: [2]i32 = undefined;
    var writer_costs: [2]i32 = undefined;
    for ([_]usize{ 10, 10_000 }, &costs, &writer_costs) |history, *cost, *writer_cost| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const root = try configureTestSession(&storage, "finished-frontier-root");
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
        const seed = try std.testing.allocator.printSentinel(
            "WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "INSERT INTO session(session_ref,workspace,provider,model,instructions_content_id,tool_set_id,permission_mode," ++
                "output_schema_content_id,revision,created_at,created_seq,birth_id,workspace_digest,workspace_key,parent_ref) " ++
                "SELECT printf('%06d',value),'/','codex','model-a',1,1,0,NULL,1,1,value+100,value+100,zeroblob(32),1,'{1s}' FROM sequence; " ++
                "WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_at,outcome_position,outcome_content_id) " ++
                "SELECT value,printf('%06d',value),value,value,1,'completed',1,1,1 FROM sequence",
            .{ history, root.slice() },
            0,
        );
        defer std.testing.allocator.free(seed);
        try sqlite.exec(storage.sqliteDatabase(), seed);
        try store_testing.fixtureRevisions(storage.sqliteDatabase());
        _ = statementWorkSince(storage.sqliteDatabase());
        try tests.refreshFrontierForTesting(&storage, root.slice());
        var statement = c.sqlite3_next_stmt(storage.sqliteDatabase(), null);
        var writer_measured = false;
        while (statement) |each| : (statement = c.sqlite3_next_stmt(storage.sqliteDatabase(), each)) {
            if (!std.mem.startsWith(u8, std.mem.span(c.sqlite3_sql(each)), reconcile_read)) continue;
            try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_stmt_status(each, c.SQLITE_STMTSTATUS_RUN, 0));
            writer_cost.* = c.sqlite3_stmt_status(each, c.SQLITE_STMTSTATUS_VM_STEP, 0);
            writer_measured = true;
        }
        try std.testing.expect(writer_measured);
        for (0..2) |pass| {
            _ = statementWorkSince(storage.sqliteDatabase());
            const entry = try store_core.enterUnnamed(storage.testingLane(), .none);
            defer entry.release();
            var a: reads_domain.ReadAccess = .open(&entry);
            defer a.deinit();
            var work = [_]report_domain.WorkRead{.{ .session = root.slice() }};
            try report_domain.readWorks(&a, &work);
            try std.testing.expect(work[0].inputs.owed_since == null);
            try std.testing.expect((try work[0].work(1, 1)).state == .idle);
            if (pass == 0) continue;
            statement = c.sqlite3_next_stmt(storage.sqliteDatabase(), null);
            var measured = false;
            while (statement) |each| : (statement = c.sqlite3_next_stmt(storage.sqliteDatabase(), each)) {
                if (!std.mem.startsWith(u8, std.mem.span(c.sqlite3_sql(each)), "SELECT (SELECT obligation_since FROM session WHERE session_ref=")) continue;
                try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_stmt_status(each, c.SQLITE_STMTSTATUS_RUN, 0));
                cost.* = c.sqlite3_stmt_status(each, c.SQLITE_STMTSTATUS_VM_STEP, 0);
                measured = true;
            }
            try std.testing.expect(measured);
        }
    }
    std.debug.print("obligation finished children: 10={d} VM steps; 10000={d} VM steps\n", .{ costs[0], costs[1] });
    try std.testing.expectEqual(costs[0], costs[1]);
    std.debug.print("obligation reconcile read, finished children: 10={d} VM steps; 10000={d} VM steps\n", .{ writer_costs[0], writer_costs[1] });
    try std.testing.expectEqual(writer_costs[0], writer_costs[1]);
}

test "obligation reconciliation cost is flat in completed background Actions" {
    var costs: [2]i32 = undefined;
    for ([_]usize{ 10, 10_000 }, &costs) |history, *cost| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const root = try configureTestSessionAsk(&storage, "background-frontier-root");
        try submitTestMessage(&storage, &tmp, "background-cost-file", "background-cost-message", root.slice(), "work");
        try store_testing.exec(&storage, "UPDATE admission SET admitted_at=9 WHERE command_key='background-cost-message'", .{});
        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try settleTwoActionsForTesting(&storage, &tmp, binding, "background-cost-calls");
        const first = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation", .{});
        const last = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation", .{});
        try denyForTesting(&storage, root.slice(), "background-cost-deny-first", first);
        try denyForTesting(&storage, root.slice(), "background-cost-deny-last", last);
        const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try store_testing.settleItemsForTesting(&storage, &tmp, continuation, &.{"{\"type\":\"message\",\"id\":\"background-cost-answer\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done.\"}]}"}, "Done.");
        try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
        const seed = try std.testing.allocator.printSentinel(
            "WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<{0}) " ++
                "INSERT INTO action_operation(action_id,parent_operation_id,call_ordinal,session_ref,tool_kind,permission_revision,authorized," ++
                "resolution_code,resolution_content_id,acceptance_position,resolved_at,background_content_id,background_position,background_at) " ++
                "SELECT value+{3},{2},value+2,'{1s}',1,1,0,'denied',1,value*2+100,1,1,value*2+99,1 FROM sequence",
            .{ history, root.slice(), binding.operation_id, last },
            0,
        );
        defer std.testing.allocator.free(seed);
        try sqlite.exec(storage.sqliteDatabase(), seed);
        try std.testing.expectEqual(history, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE background_position IS NOT NULL AND resolution_code IS NOT NULL", .{}));
        for (0..2) |pass| {
            {
                const entry = try store_core.enterUnnamed(storage.testingLane(), .none);
                defer entry.release();
                var a: reads_domain.ReadAccess = .open(&entry);
                defer a.deinit();
                var work = [_]report_domain.WorkRead{.{ .session = root.slice() }};
                try report_domain.readWorks(&a, &work);
                try std.testing.expect(work[0].inputs.owed_since == null);
                try std.testing.expect((try work[0].work(1, 1)).state == .finished);
            }
            if (pass == 1) break;
            _ = statementWorkSince(storage.sqliteDatabase());
            try tests.refreshFrontierForTesting(&storage, root.slice());
            var statement = c.sqlite3_next_stmt(storage.sqliteDatabase(), null);
            var measured = false;
            while (statement) |each| : (statement = c.sqlite3_next_stmt(storage.sqliteDatabase(), each)) {
                if (!std.mem.startsWith(u8, std.mem.span(c.sqlite3_sql(each)), reconcile_read)) continue;
                try std.testing.expectEqual(@as(c_int, 1), c.sqlite3_stmt_status(each, c.SQLITE_STMTSTATUS_RUN, 0));
                cost.* = c.sqlite3_stmt_status(each, c.SQLITE_STMTSTATUS_VM_STEP, 0);
                measured = true;
            }
            try std.testing.expect(measured);
        }
        try std.testing.expect(!storage.isFenced());
    }
    std.debug.print("obligation reconcile read, completed background Actions: 10={d} VM steps; 10000={d} VM steps\n", .{ costs[0], costs[1] });
    try std.testing.expectEqual(costs[0], costs[1]);
}

test "Session work dates a tool group by its last acceptance, even when the clock stepped back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;

    const ask = try configureTestSessionAsk(&storage, "stepped-ask");
    try submitTestMessage(&storage, &tmp, "stepped-ask-input", "stepped-ask-input", ask.slice(), "propose");
    try settleTwoActionsForTesting(&storage, &tmp, (try storage.admitNextModelAttempt(.{})).?.permit.binding, "stepped-ask-calls");
    const first = try store_testing.sqlite_only.queryU64(&storage, "SELECT min(action_id) FROM action_operation", .{});
    try denyForTesting(&storage, ask.slice(), "stepped-deny-first", first);
    try store_testing.sqlite_only.exec(&storage, "UPDATE model_call SET resolved_at=300;UPDATE action_operation SET resolved_at=100 WHERE resolution_code IS NOT NULL", .{});
    try std.testing.expectEqual(@as(u64, 100), try expectOneWork(&storage, &tmp, ask.slice(), "approval"));
    try denyForTesting(&storage, ask.slice(), "stepped-deny-second", try store_testing.sqlite_only.queryU64(&storage, "SELECT max(action_id) FROM action_operation", .{}));
    try store_testing.sqlite_only.exec(&storage, "UPDATE action_operation SET resolved_at=" ++
        "CASE WHEN acceptance_position=(SELECT max(acceptance_position) FROM action_operation) THEN 50 ELSE 100 END", .{});
    try std.testing.expectEqual(@as(u64, 50), try expectOneWork(&storage, &tmp, ask.slice(), "pending"));

    const bypass = try configureTestSessionAsk(&storage, "stepped-bypass");
    var update: wire_request.ConfigureCommand = .{};
    try update.key.set("stepped-bypass-mode");
    try update.session.set(bypass.slice());
    update.configuration.permission_mode.state = .value;
    try update.configuration.permission_mode.value.set("bypass");
    try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
    try submitTestMessage(&storage, &tmp, "stepped-bypass-input", "stepped-bypass-input", bypass.slice(), "propose");
    try settleTwoActionsForTesting(&storage, &tmp, (try storage.admitNextModelAttempt(.{})).?.permit.binding, "stepped-bypass-calls");
    const action = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
    _ = try storage.settleActionAttempt(action, .succeeded, "Bash succeeded.", .{});
    var sql: [256]u8 = undefined;
    try sqlite.exec(storage.sqliteDatabase(), try std.fmt.bufPrintSentinel(&sql, "UPDATE model_call SET resolved_at=300 WHERE session_ref='{0s}';" ++
        "UPDATE action_operation SET decided_at=300 WHERE session_ref='{0s}';" ++
        "UPDATE action_operation SET resolved_at=70 WHERE session_ref='{0s}' AND resolution_code IS NOT NULL", .{bypass.slice()}, 0));
    try std.testing.expectEqual(@as(u64, 70), try expectOneWork(&storage, &tmp, bypass.slice(), "pending"));
    try std.testing.expect(!storage.isFenced());
}

fn reconcileReadRuns(database: *c.sqlite3) i64 {
    var runs: i64 = 0;
    var statement = c.sqlite3_next_stmt(database, null);
    while (statement) |each| : (statement = c.sqlite3_next_stmt(database, each)) {
        if (std.mem.startsWith(u8, std.mem.span(c.sqlite3_sql(each)), reconcile_read)) runs += c.sqlite3_stmt_status(each, c.SQLITE_STMTSTATUS_RUN, 0);
    }
    return runs;
}

test "local obligation reconciliation follows inputs and sends changed minima one hop" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const lone = try configureTestSession(&storage, "lone-obligation");
    const database = storage.sqliteDatabase();
    const saved = "SELECT coalesce(obligation_since,0) FROM session WHERE session_ref=?1";
    const admitted = "SELECT admitted_at FROM admission WHERE command_key='lone-message'";
    _ = statementWorkSince(database);
    try submitTestMessage(&storage, &tmp, "lone-file", "lone-message", lone.slice(), "work");
    try std.testing.expectEqual(try store_testing.queryU64(&storage, admitted, .{}), try store_testing.queryU64(&storage, saved, .{lone.slice()}));
    const input_reads = reconcileReadRuns(database);
    try std.testing.expect(input_reads > 0);
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqual(input_reads, reconcileReadRuns(database));
    try std.testing.expectEqual(try store_testing.queryU64(&storage, admitted, .{}), try store_testing.queryU64(&storage, saved, .{lone.slice()}));
    try store_testing.settleItemsForTesting(&storage, &tmp, binding, &.{"{\"type\":\"message\",\"id\":\"lone-answer\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done.\"}]}"}, "Done.");
    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, saved, .{lone.slice()}));
    try std.testing.expect(reconcileReadRuns(database) > 0);

    const child = try configureTestSession(&storage, "tree-obligation-child");
    try store_testing.attach(&storage, lone.slice(), child.slice());
    _ = statementWorkSince(database);
    try submitTestMessage(&storage, &tmp, "tree-file", "tree-message", child.slice(), "work");
    try std.testing.expect(reconcileReadRuns(database) > 0);
    try store_testing.drainPeerMail(&storage);
    const child_admitted = try store_testing.queryU64(&storage, "SELECT admitted_at FROM admission WHERE command_key='tree-message'", .{});
    try std.testing.expectEqual(child_admitted, try store_testing.queryU64(&storage, saved, .{lone.slice()}));
    _ = statementWorkSince(database);
    const child_attempt = (try storage.admitNextModelAttempt(.{})).?;
    try std.testing.expectEqualStrings(child.slice(), &child_attempt.watch.?.session);
    try std.testing.expect(reconcileReadRuns(database) > 0);
    try std.testing.expectEqual(child_admitted, try store_testing.queryU64(&storage, saved, .{child.slice()}));
}

test "a parent drops the deleted child's debt when Stop answers gone after reopen" {
    for ([_]bool{ true, false }) |failed_turn| {
        errdefer std.debug.print("failed turn {}\n", .{failed_turn});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        var opened = true;
        defer if (opened) storage.close() catch unreachable;
        const parent = try configureTestSession(&storage, "gone-child-parent");
        try submitTestMessage(&storage, &tmp, "gone-child-parent-file", "gone-child-parent-message", parent.slice(), "work");
        const turn = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        if (failed_turn) {
            try storage.settleModelAttemptFailure(turn, .{ .uncorrelated = "provider_authentication_backend_failed" }, .ordinary, .{});
        } else {
            try store_testing.settleItemsForTesting(&storage, &tmp, turn, &.{"{\"type\":\"message\",\"id\":\"parent-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}"}, "done");
        }
        const child = try configureTestSession(&storage, "gone-child");
        try store_testing.attach(&storage, parent.slice(), child.slice());
        try submitTestMessage(&storage, &tmp, "gone-child-file", "gone-child-message", child.slice(), "work");
        try store_testing.drainPeerMail(&storage);
        const owed = "SELECT count(*) FROM session WHERE session_ref=?1 AND obligation_since IS NOT NULL";
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, owed, .{parent.slice()}));
        var retry: protocol.SessionRetryCommand = .{ .retry_offer = turn.turn_id };
        try retry.session.set(parent.slice());
        try retry.key.set("gone-child-blocked");
        try std.testing.expect(storage.retrySession(&retry, .{}) != .accepted);
        try store_testing.sqlite_only.withoutForeignKeys(&storage, "DELETE FROM session WHERE session_ref=?1", .{child.slice()});
        try storage.close();
        opened = false;
        try testingStore(&storage, &tmp, std.testing.io);
        opened = true;
        var stop = try tests.completeSessionStop("gone-child-probe", parent.slice());
        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
        try store_testing.drainPeerMail(&storage);
        try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, owed, .{parent.slice()}));
        try retry.key.set("gone-child-retry");
        try std.testing.expect(storage.retrySession(&retry, .{}) != .accepted);
        try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_child WHERE sender_ref=?1 AND retired=1", .{parent.slice()}));
    }
}
