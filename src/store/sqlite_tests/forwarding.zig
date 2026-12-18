const shared_fixtures = @import("../sqlite_tests.zig");
const tests = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const content_domain = @import("../domain/content.zig");
const sqlite = @import("../sqlite.zig");
const store_testing = @import("../testing.zig");
const c = sqlite.c;
const ContentReader = content_domain.ContentReader;
const configureTestSession = store_testing.configureTestSession;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const submitTestMessage = store_testing.submitTestMessage;
const configureTestSessionAsk = tests.configureTestSessionAsk;
const testingStore = store_testing.testingSqliteStore;
const TestingSteps = shared_fixtures.TestingSteps;
const expectDenseSessionPositions = shared_fixtures.expectDenseSessionPositions;
const expectOnlyForwardsThenIdle = shared_fixtures.expectOnlyForwardsThenIdle;

const ApprovalTrace = struct {
    database: *c.sqlite3,
    positioned_reads: usize = 0,
    transactional_reads: usize = 0,
    receipts: usize = 0,
    authorizations: usize = 0,

    fn traced(_: c_uint, context: ?*anyopaque, _: ?*anyopaque, text: ?*anyopaque) callconv(.c) c_int {
        const trace: *ApprovalTrace = @ptrCast(@alignCast(context.?));
        const sql = std.mem.span(@as([*:0]const u8, @ptrCast(text.?)));
        const inside = c.sqlite3_get_autocommit(trace.database) == 0;
        if (std.mem.indexOf(u8, sql, "session_inbox") != null and (std.mem.indexOf(u8, sql, "f.position IS NOT NULL") != null or std.mem.indexOf(u8, sql, "f.position=k.position") != null)) {
            trace.positioned_reads += 1;
            if (inside) trace.transactional_reads += 1;
        }
        if (inside and std.mem.startsWith(u8, sql, "INSERT INTO command(")) trace.receipts += 1;
        if (inside and std.mem.startsWith(u8, sql, "UPDATE action_operation ") and std.mem.indexOf(u8, sql, "authorized=1") != null) trace.authorizations += 1;
        return 0;
    }
};

test "K4 ancestor approvals preserve origin and require delivered authority" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const root = try configureTestSession(&storage, "k4-root");
    const parent = try configureTestSession(&storage, "k4-parent");
    const child = try configureTestSessionAsk(&storage, "k4-child");
    const stranger = try configureTestSession(&storage, "k4-stranger");
    try store_testing.attach(&storage, root.slice(), parent.slice());
    try store_testing.attach(&storage, parent.slice(), child.slice());
    try submitTestMessage(&storage, &tmp, "k4-input", "k4-input", child.slice(), "propose");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try tests.settleTwoActionsForTesting(&storage, &tmp, model, "k4-calls");
    const own = try store_core.activityPageForTesting(&storage, .{ .session = child, .kinds = .initOne(.approval_requested) });
    try std.testing.expectEqual(@as(usize, 2), own.count);
    const action = own.items[0].value.approval_requested.action;
    for ([_][]const u8{ root.slice(), stranger.slice() }, 0..) |target, i| {
        var denied: protocol.PermissionDecisionCommand = .{ .action_id = action, .decision = .allow_once };
        try denied.key.set(if (i == 0) "k4-undelivered" else "k4-unrelated");
        try denied.session.set(target);
        const reply = storage.decidePermission(&denied, .{});
        try std.testing.expect(reply == .rejected);
        try std.testing.expectEqual(protocol.PermissionDecisionRejection.target_mismatch, reply.rejected.code);
    }
    try expectOnlyForwardsThenIdle(&storage);
    for ([_]@TypeOf(root){ child, parent, root }) |session| {
        const page = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.approval_requested) });
        try std.testing.expectEqual(own.count, page.count);
        for (page.items[0..page.count], own.items[0..own.count]) |actual, expected| {
            try store_testing.expectApproval(expected.value.approval_requested, actual.value.approval_requested);
            try std.testing.expectEqualStrings(child.slice(), actual.value.approval_requested.session.slice());
        }
    }
    var allow: protocol.PermissionDecisionCommand = .{ .action_id = action, .decision = .allow_once };
    try allow.key.set("k4-undelivered");
    try allow.session.set(root.slice());
    const early = storage.decidePermission(&allow, .{}).rejected;
    try std.testing.expect(early.replayed and early.code == .target_mismatch);
    try allow.key.set("k4-allow");
    {
        const deferral = storage.queue().deferOnThisThread();
        defer deferral.end();
        var trace: ApprovalTrace = .{ .database = storage.sqliteDatabase() };
        _ = c.sqlite3_trace_v2(trace.database, c.SQLITE_TRACE_STMT, ApprovalTrace.traced, &trace);
        defer _ = c.sqlite3_trace_v2(trace.database, 0, null, null);
        try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
        try std.testing.expectEqual(1, trace.positioned_reads);
        try std.testing.expectEqual(1, trace.receipts);
        try std.testing.expectEqual(1, trace.authorizations);
        const history = try store_core.activityPageForTesting(&storage, .{ .session = root, .kinds = .initOne(.approval_requested) });
        try store_testing.expectApproval(own.items[0].value.approval_requested, history.items[0].value.approval_requested);
        try std.testing.expect(trace.positioned_reads > 1);
        try std.testing.expectEqual(0, trace.transactional_reads);
        try std.testing.expectEqual(storage.commitGeneration(), storage.settledGeneration());
    }
    const replay = storage.decidePermission(&allow, .{});
    try std.testing.expect(replay == .accepted);
    try std.testing.expect(replay.accepted.replayed);
    var changed = allow;
    changed.session = child;
    try std.testing.expect(storage.decidePermission(&changed, .{}) == .conflict);
    changed = allow;
    changed.decision = .deny;
    try std.testing.expect(storage.decidePermission(&changed, .{}) == .conflict);
    try changed.key.set("k4-stale");
    try std.testing.expectEqual(.action_not_pending, storage.decidePermission(&changed, .{}).rejected.code);
    try std.testing.expect(storage.decidePermission(&changed, .{}).rejected.replayed);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT authorized FROM action_operation WHERE action_id=?1 AND session_ref=?2", .{ action, child.slice() }));
    const other = own.items[1].value.approval_requested.action;
    try store_testing.sqlite_only.exec(&storage, "UPDATE session_inbox SET source_ref=?1 WHERE target_ref=?2 AND kind='approval' AND source_id=?3", .{ stranger.slice(), root.slice(), other });
    changed.action_id = other;
    try changed.key.set("k4-wrong-origin");
    try std.testing.expectEqual(.target_mismatch, storage.decidePermission(&changed, .{}).rejected.code);
}

test "K4 ancestor denial positions results in child and continues child turn" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const root = try configureTestSession(&storage, "k4-root");
    const parent = try configureTestSession(&storage, "k4-parent");
    const child = try configureTestSessionAsk(&storage, "k4-child");
    const stranger = try configureTestSession(&storage, "k4-stranger");
    try store_testing.attach(&storage, root.slice(), parent.slice());
    try store_testing.attach(&storage, parent.slice(), child.slice());
    try submitTestMessage(&storage, &tmp, "k4-input", "k4-input", child.slice(), "propose");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try tests.settleTwoActionsForTesting(&storage, &tmp, model, "k4-calls");
    const own = try store_core.activityPageForTesting(&storage, .{ .session = child, .kinds = .initOne(.approval_requested) });
    try std.testing.expectEqual(@as(usize, 2), own.count);
    const action = own.items[0].value.approval_requested.action;
    for ([_][]const u8{ root.slice(), stranger.slice() }, 0..) |target, i| {
        var denied: protocol.PermissionDecisionCommand = .{ .action_id = action, .decision = .deny };
        try denied.key.set(if (i == 0) "k4-undelivered" else "k4-unrelated");
        try denied.session.set(target);
        const reply = storage.decidePermission(&denied, .{});
        try std.testing.expect(reply == .rejected);
        try std.testing.expectEqual(protocol.PermissionDecisionRejection.target_mismatch, reply.rejected.code);
    }
    try expectOnlyForwardsThenIdle(&storage);
    for ([_]@TypeOf(root){ child, parent, root }) |session| {
        const page = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.approval_requested) });
        try std.testing.expectEqual(own.count, page.count);
        for (page.items[0..page.count], own.items[0..own.count]) |actual, expected| {
            try store_testing.expectApproval(expected.value.approval_requested, actual.value.approval_requested);
            try std.testing.expectEqualStrings(child.slice(), actual.value.approval_requested.session.slice());
        }
    }
    var first: protocol.PermissionDecisionCommand = .{ .action_id = action, .decision = .deny, .session = root };
    try first.key.set("k4-deny-first");
    try std.testing.expect(storage.decidePermission(&first, .{ .before_commit = true }) == .infrastructure_failure);
    try storage.close();
    try testingStore(&storage, &tmp, std.testing.io);
    try std.testing.expect(!try storage.commandExists(first.key.slice()));
    try std.testing.expect(!storage.decidePermission(&first, .{}).accepted.replayed);
    try std.testing.expect(storage.decidePermission(&first, .{}).accepted.replayed);
    const saved = try store_testing.observeCommandForTesting(&storage, first.key.slice());
    try std.testing.expectEqualStrings(root.slice(), saved.target.slice());
    try std.testing.expectEqual(action, saved.kind.permission_decision.action_id);
    try std.testing.expectEqual(.deny, saved.kind.permission_decision.decision);
    const second = own.items[1].value.approval_requested.action;
    var deny: protocol.PermissionDecisionCommand = .{ .action_id = second, .decision = .deny };
    try deny.key.set("k4-deny-second");
    try deny.session.set(parent.slice());
    try std.testing.expect(storage.decidePermission(&deny, .{}) == .accepted);
    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE session_ref=?1 AND resolution_code='denied' AND acceptance_position IS NOT NULL", .{child.slice()}));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE session_ref=?1", .{root.slice()}));
    try expectDenseSessionPositions(&storage, child.slice());
    try expectDenseSessionPositions(&storage, parent.slice());
    try expectDenseSessionPositions(&storage, root.slice());
    const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqual(model.turn_id, continuation.turn_id);
    try std.testing.expectEqual(model.operation_id + 1, continuation.operation_id);
}

test "K4 ending hops rollback reopen once and never backfill frozen feeds" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    storage.testing_legacy_mail = true;
    defer storage.close() catch unreachable;
    const root = try configureTestSession(&storage, "k4-ending-root");
    const parent = try configureTestSession(&storage, "k4-ending-parent");
    const child = try configureTestSession(&storage, "k4-ending-child");
    try store_testing.attach(&storage, root.slice(), parent.slice());
    try store_testing.attach(&storage, parent.slice(), child.slice());
    try submitTestMessage(&storage, &tmp, "k4-ending-input", "k4-ending-input", child.slice(), "answer");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const item = "{\"type\":\"message\",\"id\":\"k4-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"preserved answer\"}]}";
    try settleItemsForTesting(&storage, &tmp, model, &.{item}, "preserved answer");
    const own = try store_core.activityPageForTesting(&storage, .{ .session = child, .kinds = .initOne(.turn_ended) });
    try std.testing.expectEqual(@as(usize, 1), own.count);
    const frozen = try store_core.activityPageForTesting(&storage, .{ .session = root, .kinds = .initOne(.turn_ended) });
    try std.testing.expectEqual(@as(usize, 0), frozen.count);
    try std.testing.expect(try store_testing.deliverChildEnding(&storage, model.turn_id, .{}));
    const second = (try storage.nextDelivery()).?;
    try std.testing.expectEqual(.event, second.row.kind);
    try std.testing.expectEqualStrings(root.slice(), second.target());
    try std.testing.expectEqual(model.turn_id, second.row.cause_position.get());
    try std.testing.expectError(error.InjectedCommitFailure, storage.receiveEnding(&second, null, .{ .before_commit = true }));
    try storage.close();
    try testingStore(&storage, &tmp, std.testing.io);
    storage.testing_legacy_mail = true;
    const retry_mail = (try storage.nextDelivery()).?;
    try std.testing.expectEqualStrings(second.key.slice(), retry_mail.key.slice());
    try std.testing.expectEqual(.applied, try storage.receiveEnding(&retry_mail, null, .{}));
    try std.testing.expectEqual(.replayed, try storage.receiveEnding(&retry_mail, null, .{}));
    try std.testing.expect(try storage.acknowledgeDelivery(&retry_mail, .{}));
    try std.testing.expect(try storage.nextDelivery() == null);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
    try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{root.slice()}));
    try std.testing.expect(try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true }) == null);
    const prefix = try store_core.activityPageForTesting(&storage, .{ .session = root, .end = frozen.end, .kinds = .initOne(.turn_ended) });
    try std.testing.expectEqual(@as(usize, 0), prefix.count);
    for ([_]@TypeOf(root){ parent, root }) |session| {
        const page = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.turn_ended) });
        try std.testing.expectEqual(@as(usize, 1), page.count);
        try std.testing.expectEqualDeep(own.items[0].value.turn_ended, page.items[0].value.turn_ended);
        try std.testing.expectEqualStrings(child.slice(), page.items[0].value.turn_ended.session.slice());
        const location = try storage.openActivityContent(&.{ .session = session, .position = page.items[0].position });
        var reader: ContentReader = undefined;
        reader.open(location);
        defer reader.close();
        var bytes: [64]u8 = undefined;
        const count = try reader.read(0, &bytes);
        try std.testing.expectEqualStrings("preserved answer", bytes[0..count]);
        var search: protocol.ActivitySearch = .{ .session = session, .kinds = .initOne(.turn_ended) };
        try search.query.set("preserved answer");
        const found = try std.testing.allocator.create(protocol.ActivitySearchFacts);
        defer std.testing.allocator.destroy(found);
        try storage.searchActivity(&search, found);
        try std.testing.expectEqual(@as(usize, 1), found.count);
        try std.testing.expectEqual(page.items[0].position, found.items[0].position);
        try std.testing.expectEqual(page.items[0].ordinal, found.items[0].ordinal);
        try expectDenseSessionPositions(&storage, session.slice());
    }
    try std.testing.expectEqual(@as(u64, 2), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE kind='ending' AND position IS NOT NULL", .{}));
}

test "K4 forwarded approval hydration steps exclude prior forward history" {
    const Measure = struct {
        fn run(history: u64) !u64 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try testingStore(&storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try configureTestSession(&storage, "k4-cost-parent");
            const child = try configureTestSessionAsk(&storage, "k4-cost-child");
            try submitTestMessage(&storage, &tmp, "k4-cost-input", "k4-cost-input", child.slice(), "propose");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try tests.settleTwoActionsForTesting(&storage, &tmp, model, "k4-cost-calls");
            const start = try store_testing.sqlite_only.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{parent.slice()});
            const child_start = try store_testing.sqlite_only.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{child.slice()});
            const sequence = "WITH RECURSIVE sequence(value) AS (VALUES(1) UNION ALL SELECT value+1 FROM sequence WHERE value<?1) ";
            try store_testing.sqlite_only.exec(&storage, sequence ++
                "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,output_reservation,attempt_ordinal,resolution_code,resolved_at,output_item_count,tool_set_id,context_window) " ++
                "SELECT value+1000000,turn_id,session_ref,settings_revision,input_cutoff,?3+3*(value-1),output_reservation,attempt_ordinal,resolution_code,resolved_at,1,tool_set_id,context_window FROM model_call CROSS JOIN sequence WHERE operation_id=?2", .{ history, model.operation_id, child_start });
            try store_testing.sqlite_only.exec(&storage, sequence ++
                "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,extras_content_id,part_count," ++
                "call_ordinal,name_content_id,call_id_content_id,arguments_content_id,call_label,call_subject,field_metadata,action_kind) " ++
                "SELECT value+1000000,0,session_ref,?3+3*(value-1)+1,item_kind,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,extras_content_id,part_count," ++
                "0,name_content_id,call_id_content_id,arguments_content_id,call_label,call_subject,field_metadata,action_kind " ++
                "FROM model_output_item CROSS JOIN sequence WHERE operation_id=?2 AND item_ordinal=0", .{ history, model.operation_id, child_start });
            try store_testing.sqlite_only.exec(&storage, sequence ++
                "INSERT INTO action_operation(action_id,parent_operation_id,call_ordinal,session_ref,tool_kind,permission_revision,authorized,approval_position) " ++
                "SELECT value+1000000,value+1000000,0,session_ref,tool_kind,permission_revision,0,?3+3*(value-1)+2 FROM action_operation CROSS JOIN sequence WHERE parent_operation_id=?2 AND call_ordinal=0", .{ history, model.operation_id, child_start });
            try store_testing.sqlite_only.exec(&storage, sequence ++
                "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,applied_at,outcome) SELECT value,?2,?3,'approval',value+1000000,?4+value-1,1,'applied' FROM sequence", .{ history, parent.slice(), child.slice(), start });
            try store_testing.sqlite_only.exec(&storage, "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,applied_at,outcome) SELECT ?1+call_ordinal+1,?2,session_ref,'approval',action_id,?3+?1+call_ordinal,1,'applied' FROM action_operation WHERE parent_operation_id=?4", .{ history, parent.slice(), start, model.operation_id });
            try store_testing.sqlite_only.exec(&storage, "UPDATE session_state SET next_position=next_position+?1+2 WHERE session_ref=?2", .{ history, parent.slice() });
            try store_testing.sqlite_only.exec(&storage, "UPDATE session_state SET next_position=next_position+3*?1 WHERE session_ref=?2", .{ history, child.slice() });
            var verify: protocol.ActivityPage = .{ .session = parent, .kinds = .initOne(.approval_requested) };
            var seen: usize = 0;
            while (true) {
                const page = try store_core.activityPageForTesting(&storage, verify);
                for (page.items[0..page.count]) |row| try std.testing.expectEqualStrings(child.slice(), row.value.approval_requested.session.slice());
                seen += page.count;
                if (!page.more) break;
                const last = page.items[page.count - 1];
                verify.end = page.end;
                verify.position = last.position;
                verify.ordinal = last.ordinal;
            }
            try std.testing.expectEqual(history + 2, seen);
            const request: protocol.ActivityPage = .{ .session = parent, .direction = .backward, .kinds = .initOne(.approval_requested), .limit = 1 };
            _ = try store_core.activityPageForTesting(&storage, request);
            var counter: TestingSteps = .{};
            counter.begin(storage.sqliteDatabase());
            defer counter.end(storage.sqliteDatabase());
            const page = try store_core.activityPageForTesting(&storage, request);
            try std.testing.expectEqual(@as(usize, 1), page.count);
            try std.testing.expectEqualStrings(child.slice(), page.items[0].value.approval_requested.session.slice());
            return counter.steps;
        }
    };
    const small = try Measure.run(32);
    const large = try Measure.run(10_000);
    try std.testing.expect(large <= small + 100);
}

test "K4 malformed delivered approval forwards damage their Session on page cursor and direct hydration" {
    for (0..3) |route| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const parent = try configureTestSession(&storage, "k4-corrupt-parent");
        const child = try configureTestSessionAsk(&storage, "k4-corrupt-child");
        var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
        const workspace = try store_testing.canonicalCwd(std.testing.io, &workspace_buffer);
        var bypass = try store_testing.completeConfiguration("k4-corrupt-bypass", child.slice(), workspace, "model-a");
        bypass.configuration.permission_mode.state = .value;
        try bypass.configuration.permission_mode.value.set("bypass");
        try std.testing.expect(try storage.configure(&bypass, .{}) == .accepted);
        try submitTestMessage(&storage, &tmp, "k4-corrupt-input", "k4-corrupt-input", child.slice(), "propose");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try tests.settleTwoActionsForTesting(&storage, &tmp, model, "k4-corrupt-calls");
        const action = try store_testing.sqlite_only.queryU64(&storage, "SELECT min(action_id) FROM action_operation WHERE session_ref=?1", .{child.slice()});
        try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND authorized=1 AND approval_position IS NULL", .{action}));
        const position = try store_testing.sqlite_only.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{parent.slice()});
        try store_testing.sqlite_only.exec(&storage, "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,applied_at,outcome) VALUES(1,?1,?2,'approval',?3,?4,1,'applied')", .{ parent.slice(), child.slice(), action, position });
        try store_testing.sqlite_only.exec(&storage, "UPDATE session_state SET next_position=next_position+1 WHERE session_ref=?1", .{parent.slice()});
        const result: anyerror!void = switch (route) {
            0 => if (store_core.activityPageForTesting(&storage, .{ .session = parent, .kinds = .initOne(.approval_requested) })) |_| {} else |err| err,
            1 => if (store_core.activityPageForTesting(&storage, .{ .session = parent, .position = position, .ordinal = 0 })) |_| {} else |err| err,
            else => if (storage.openActivityContent(&.{ .session = parent, .position = position, .ordinal = 0 })) |_| {} else |err| err,
        };
        try std.testing.expectError(error.SessionDamaged, result);
        try std.testing.expect(!storage.isFenced());
    }
}
