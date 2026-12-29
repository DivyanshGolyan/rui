const std = @import("std");
const rsql = @import("../rsql.zig");

pub const facts = rsql.Read(.{
    .sql = "SELECT h.next_position AS history_end," ++
        "(SELECT o.admission_position FROM model_call o WHERE o.operation_id=h.open_operation_id AND o.session_ref=h.session_ref) AS open_call," ++
        "(SELECT o.admission_position FROM turn t JOIN model_call o ON o.operation_id=t.operation_id AND o.session_ref=t.session_ref " ++
        "WHERE t.turn_id=h.open_turn_id AND t.session_ref=h.session_ref AND o.resolution_code='tool_proposals' " ++
        "AND NOT EXISTS(SELECT 1 FROM conversation_entry g WHERE g.source_operation_id=o.operation_id AND g.entry_kind=7)) AS unfulfilled_call," ++
        "(SELECT coalesce((SELECT e.session_position FROM conversation_entry e WHERE e.session_ref=m.session_ref " ++
        "AND e.session_position>coalesce((SELECT p.admission_position FROM model_call p WHERE p.session_ref=m.session_ref " ++
        "AND p.admission_position<c.admission_position ORDER BY p.admission_position DESC LIMIT 1),0) " ++
        "AND e.session_position<c.admission_position AND (e.entry_kind IN (1,4,5) OR (e.entry_kind=2 AND e.source_revision IS NOT NULL)) " ++
        "ORDER BY e.session_position LIMIT 1),c.admission_position) " ++
        "FROM conversation_entry m JOIN model_call c ON c.session_ref=m.session_ref AND c.admission_position>m.session_position " ++
        "WHERE m.session_ref=h.session_ref AND m.session_position=?2 AND m.entry_kind=1 ORDER BY c.admission_position LIMIT 1) AS opening_start," ++
        "CASE WHEN ?2 IS NULL THEN h.open_turn_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM command s WHERE s.selected_turn_id=h.open_turn_id) " ++
        "ELSE EXISTS(SELECT 1 FROM conversation_entry m WHERE m.session_ref=h.session_ref AND m.session_position=?2 AND m.turn_id=" ++
        "(SELECT p.turn_id FROM model_call p @index(model_call_admission) WHERE p.session_ref=h.session_ref AND p.admission_position<?2 " ++
        "ORDER BY p.admission_position DESC LIMIT 1)) END AS splits_turn " ++
        "FROM session_state h WHERE h.session_ref=?1",
    .Args = struct { session: []const u8, message: ?u64 },
    .Row = struct { history_end: u64, open_call: ?u64, unfulfilled_call: ?u64, opening_start: ?u64, splits_turn: bool },
    .cardinality = .optional,
});

pub const Point = struct {
    position: u64,
    unfinished: Unfinished,

    pub const Unfinished = enum(u8) { none, turn, call };

    pub fn closing(cut: Point) u64 {
        return switch (cut.unfinished) {
            .none => cut.position,
            .turn => cut.position + 1,
            .call => cut.position + 2,
        };
    }
};

pub fn point(found: @typeInfo(facts.Result).optional.child, message: ?u64) ?Point {
    if (message == null) {
        if (found.open_call orelse found.unfulfilled_call) |call| return .{ .position = call, .unfinished = .call };
    }
    return .{
        .position = if (message != null) found.opening_start orelse return null else found.history_end,
        .unfinished = if (found.splits_turn) .turn else .none,
    };
}

test "a fork cuts before the opening that projected the named message, else after what the running call was sent" {
    const store_testing = @import("../testing.zig");
    const fixtures = @import("../tests.zig");
    const protocol = @import("../../protocol.zig");
    const Store = @import("../Store.zig").Store;
    const forking = @import("../forking.zig");
    const Cases = struct {
        const Case = struct { name: []const u8, message: ?u64, cut: ?u64 };

        fn expect(storage: *Store, session: []const u8, cases: []const Case) !void {
            for (cases) |case| std.testing.expectEqual(case.cut, try openedCut(storage, session, case.message)) catch |err| {
                std.debug.print("{s}\n", .{case.name});
                return err;
            };
        }

        fn openedCut(storage: *Store, session: []const u8, at: ?u64) !?u64 {
            const fork = switch (try forking.openFork(storage, std.testing.io, session, at, .{})) {
                .opened => |opened| opened,
                .refused => return null,
            };
            const origin = try store_testing.queryText(128, storage, "SELECT import_source_id FROM session WHERE session_ref=?1", .{@as([]const u8, &fork)});
            var parts = std.mem.splitScalar(u8, origin.slice(), '/');
            _ = parts.next();
            return try std.fmt.parseInt(u64, parts.next().?, 10);
        }

        fn message(storage: *Store, session: []const u8, nth: u64) !u64 {
            return store_testing.queryU64(storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1 ORDER BY session_position LIMIT 1 OFFSET ?2", .{ session, nth });
        }

        fn call(storage: *Store, session: []const u8, nth: u64) !u64 {
            return store_testing.queryU64(storage, "SELECT admission_position FROM model_call WHERE session_ref=?1 ORDER BY admission_position LIMIT 1 OFFSET ?2", .{ session, nth });
        }

        fn end(storage: *Store, session: []const u8) !u64 {
            return store_testing.queryU64(storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{session});
        }

        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var configuration = try store_testing.completeConfiguration("cut-config", "", try store_testing.canonicalCwd(std.testing.io, &workspace), "model-a");
            const created = (try storage.configure(&configuration, .{})).accepted.session;
            const session = created.slice();

            var first = try store_testing.completeMessage("cut-first", session, try tmp.dir.createFile(std.testing.io, "cut-first", .{ .read = true }), "first");
            try first.text.file.?.writeStreamingAll(std.testing.io, "first");
            defer first.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(storage.submitMessageCapturedSkills(&first, null, null, &.{ .bound = .{ .agents_md = &.{.{ .directory = "/repo", .text = "root" }} } }, .{}) == .accepted);
            const opened = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const captured = try store_testing.queryU64(&storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND entry_kind=5", .{session});
            const first_at = try message(&storage, session, 0);
            try std.testing.expect(captured < first_at);
            try store_testing.submitTestMessage(&storage, &tmp, "cut-second", "cut-second", session, "second");
            try store_testing.submitTestMessage(&storage, &tmp, "cut-third", "cut-third", session, "third");
            try expect(&storage, session, &.{
                .{ .name = "running", .message = null, .cut = try call(&storage, session, 0) },
                .{ .name = "first, with its AGENTS.md", .message = first_at, .cut = captured },
                .{ .name = "not a message", .message = captured, .cut = null },
                .{ .name = "no such position", .message = try end(&storage, session), .cut = null },
            });

            try fixtures.settleMessagesForTesting(&storage, &tmp, opened, 1, false, null);
            const steered = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const second_at = try message(&storage, session, 1);
            const third_at = try message(&storage, session, 2);
            try fixtures.settleMessagesForTesting(&storage, &tmp, steered, 1, false, null);
            try expect(&storage, session, &.{
                .{ .name = "idle", .message = null, .cut = try end(&storage, session) },
                .{ .name = "steered", .message = second_at, .cut = second_at },
                .{ .name = "projected with an earlier message", .message = third_at, .cut = second_at },
                .{ .name = "first, after later turns", .message = first_at, .cut = captured },
            });

            try store_testing.submitTestMessage(&storage, &tmp, "cut-fourth", "cut-fourth", session, "fourth");
            const acting = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try fixtures.settleCallsForTesting(&storage, &tmp, acting, "cut-call", &.{.{ .item_id = "item", .name = "bash", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\"}", .decoded_arguments = "{\"description\":\"Run\",\"cmd\":\"true\"}" }});
            try expect(&storage, session, &.{
                .{ .name = "waiting for an Action", .message = null, .cut = try call(&storage, session, 2) },
                .{ .name = "the running turn's message", .message = try message(&storage, session, 3), .cut = try message(&storage, session, 3) },
            });
            try std.testing.expectEqual(@as(?u64, null), try openedCut(&storage, "zzzzzz", null));
        }
    };
    try store_testing.forEachEngine(Cases.run);
}
