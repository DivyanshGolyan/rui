const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const change_ring = @import("../../change_ring.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const reads_domain = @import("../domain/reads.zig");
const obligation_domain = @import("../domain/session_obligation.zig");
const obligation_rule = @import("../../obligation_rule.zig");
const peer = @import("../domain/peer.zig");
const rsql = @import("../rsql.zig");
const report_domain = @import("../domain/report.zig");
const store_testing = @import("../testing.zig");
const history = @import("../history.zig");
const TestingAnswerPart = store_testing.TestingAnswerPart;
const answerTestTurn = store_testing.answerTestTurn;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const submitTestMessage = store_testing.submitTestMessage;
const TestingListing = shared_fixtures.TestingListing;
const completeSessionStop = shared_fixtures.completeSessionStop;
const configureTestSessionAsk = shared_fixtures.configureTestSessionAsk;
const expectOneWork = shared_fixtures.expectOneWork;
const refreshFrontierForTesting = shared_fixtures.refreshFrontierForTesting;
const refreshFrontiersForTesting = shared_fixtures.refreshFrontiersForTesting;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const settleTwoActionsForTesting = shared_fixtures.settleTwoActionsForTesting;
const testingAgentSpec = shared_fixtures.testingAgentSpec;
const testingIdLess = shared_fixtures.testingIdLess;
const testingListRow = shared_fixtures.testingListRow;

test "obligation projection recomputes a dirty forest together in either head order" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |reverse| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const root = try configureTestSession(&storage, "forest-root");
                const left = try configureTestSession(&storage, "forest-left");
                const right = try configureTestSession(&storage, "forest-right");
                const separate = try configureTestSession(&storage, "forest-separate");
                try store_testing.attach(&storage, root.slice(), left.slice());
                try store_testing.attach(&storage, root.slice(), right.slice());
                try submitTestMessage(&storage, &tmp, "forest-left", "forest-left-task", left.slice(), "left");
                try submitTestMessage(&storage, &tmp, "forest-right", "forest-right-task", right.slice(), "right");
                try store_testing.exec(&storage, "UPDATE admission SET admitted_at=?1 WHERE session_ref=?2", .{ @as(u64, 100), left.slice() });
                try store_testing.exec(&storage, "UPDATE admission SET admitted_at=?1 WHERE session_ref=?2", .{ @as(u64, 50), right.slice() });
                try refreshFrontiersForTesting(&storage, &.{ left.slice(), right.slice() });
                try store_testing.exec(&storage, "UPDATE admission SET admitted_at=?1 WHERE session_ref=?2", .{ @as(u64, 300), left.slice() });
                try store_testing.exec(&storage, "UPDATE admission SET admitted_at=?1 WHERE session_ref=?2", .{ @as(u64, 200), right.slice() });
                const before = storage.testing_content_work.rounds;
                if (reverse) {
                    try refreshFrontiersForTesting(&storage, &.{ separate.slice(), root.slice(), right.slice(), left.slice() });
                } else {
                    try refreshFrontiersForTesting(&storage, &.{ left.slice(), right.slice(), root.slice(), separate.slice() });
                }
                if (!case.rerun) try std.testing.expectEqual(@as(u32, 2), storage.testing_content_work.rounds - before);
                try store_testing.drainPeerMail(&storage);
                try std.testing.expectEqual(@as(u64, 200), try store_testing.queryU64(&storage, "SELECT obligation_since FROM session WHERE session_ref=?1", .{root.slice()}));
                try std.testing.expectEqual(@as(u64, 300), try store_testing.queryU64(&storage, "SELECT obligation_since FROM session WHERE session_ref=?1", .{left.slice()}));
                try std.testing.expectEqual(@as(u64, 200), try store_testing.queryU64(&storage, "SELECT obligation_since FROM session WHERE session_ref=?1", .{right.slice()}));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND obligation_since IS NOT NULL", .{separate.slice()}));
                try expectOracleAgrees(&storage, &.{ root.slice(), left.slice(), right.slice(), separate.slice() }, "after the forest's heads were reconciled");
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "a changed obligation named after the Access has touched its fill of Sessions is still reconciled" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const names = [_][]const u8{ "fill-a", "fill-b", "fill-c", "fill-d", "fill-e" };
            const tasks = [_][]const u8{ "fill-a-task", "fill-b-task", "fill-c-task", "fill-d-task", "fill-e-task" };
            comptime std.debug.assert(names.len > obligation_rule.max_chains);
            var refs: [names.len]protocol.Bounded(protocol.max_session_bytes) = undefined;
            var texts: [names.len][]const u8 = undefined;
            for (names, tasks, &refs, &texts) |name, task, *ref, *text| {
                ref.* = try configureTestSession(&storage, name);
                try submitTestMessage(&storage, &tmp, name, task, ref.slice(), name);
                text.* = ref.slice();
            }
            for (&refs, 0..) |*ref, at| try store_testing.exec(&storage, "UPDATE admission SET admitted_at=?1 WHERE session_ref=?2", .{ @as(u64, 500 + at), ref.slice() });
            try refreshFrontiersForTesting(&storage, &texts);
            for (&refs, 0..) |*ref, at| try std.testing.expectEqual(@as(u64, 500 + at), try store_testing.queryU64(&storage, "SELECT obligation_since FROM session WHERE session_ref=?1", .{ref.slice()}));
        }
    }.run);
}

pub fn expectOracleAgrees(storage: *Store, sessions: []const []const u8, when: []const u8) !void {
    if (storage.usesSessionMail()) try store_testing.drainPeerMail(storage);
    var start: usize = 0;
    while (start < sessions.len) : (start += obligation_rule.max_chains) {
        try compareOracleBatch(storage, sessions[start..@min(sessions.len, start + obligation_rule.max_chains)], when);
    }
}

fn compareOracleBatch(storage: *Store, sessions: []const []const u8, when: []const u8) !void {
    var refs: [obligation_rule.max_chains]obligation_rule.Ref = undefined;
    for (sessions, refs[0..sessions.len]) |text, *ref| {
        const bytes = @typeInfo(obligation_rule.Ref).array.len;
        try std.testing.expectEqual(bytes, text.len);
        ref.* = text[0..bytes].*;
    }
    const entry = try store_core.enter(storage.testingLane(), .none);
    defer entry.release();
    var a: reads_domain.ReadAccess = .open(&entry);
    defer a.deinit();
    var oracle: obligation_domain.Oracle = .{};
    oracle.queue(&a, refs[0..sessions.len]);
    try entry.finish(store_core.Ordinary.none, a.run());
    for (sessions, 0..) |text, at| {
        const answers = oracle.answers(at);
        if (answers.saved == answers.derived) continue;
        std.debug.print("{s}, Session {s}: row states {?d}, the recursive statement derives {?d}\n", .{ when, text, answers.saved, answers.derived });
        return error.ObligationDisagreement;
    }
}

const TreeAdmission = struct {
    const model = @import("../domain/model_admission.zig");
    const members = [_][]const u8{ "left-leaf", "apart", "left", "left-sibling", "middle", "right", "right-leaf" };
    const root = members.len;
    const parents = [_]?usize{ 2, null, 4, 2, root, 4, 5 };
    const Sessions = [members.len + 1]protocol.Bounded(protocol.max_session_bytes);

    fn seed(storage: *Store, tmp: *std.testing.TmpDir, sessions: *Sessions) !void {
        sessions[root] = try configureTestSession(storage, "tree-root");
        for (members, 0..) |name, i| {
            sessions[i] = try configureTestSessionAsk(storage, name);
            var buffer: [48]u8 = undefined;
            const key = try std.fmt.bufPrint(&buffer, "warm-{s}", .{name});
            try submitTestMessage(storage, tmp, key, key, sessions[i].slice(), key);
            const attempt = (try storage.admitModelAttempt(.message, .{})).?;
            try shared_fixtures.settleMessagesForTesting(storage, tmp, attempt.permit.binding, 1, false, null);
        }
        for (parents, 0..) |parent, i| {
            const at = parent orelse continue;
            try store_testing.attach(storage, sessions[at].slice(), sessions[i].slice());
        }
        for (members, 0..) |name, i| {
            var buffer: [48]u8 = undefined;
            const key = try std.fmt.bufPrint(&buffer, "next-{s}", .{name});
            try submitTestMessage(storage, tmp, key, key, sessions[i].slice(), key);
        }
        try submitTestMessage(storage, tmp, "older-leaf", "older-leaf", sessions[0].slice(), "older");
        try store_testing.exec(storage, "UPDATE admission SET admitted_at=11 WHERE command_key=?1", .{"older-leaf"});
        try refreshFrontierForTesting(storage, sessions[0].slice());
        if (storage.usesSessionMail()) try store_testing.drainPeerMail(storage);
        try std.testing.expectEqual(11, try store_testing.queryU64(storage, "SELECT obligation_since FROM session WHERE session_ref=?1", .{sessions[root].slice()}));
    }

    fn admit(storage: *Store, out: []model.AttemptAdmission) !usize {
        _ = try storage.dispatchWork(false, .fromFree(out.len, true));
        const mapped = try @import("../../os/pages.zig").Mapped(model.AdmissionPreparation).map();
        defer mapped.unmap();
        mapped.value.init();
        defer mapped.value.deinit();
        return storage.admitModels(.message, .{}, null, mapped.value, out);
    }

    fn compare(case: *store_testing.Case) !void {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var sessions: Sessions = undefined;
        try seed(&storage, &tmp, &sessions);
        var serial_tmp = std.testing.tmpDir(.{});
        defer serial_tmp.cleanup();
        var serial: Store = undefined;
        try store_testing.StoreFork.openCurrent(case, &storage, &tmp, &serial, &serial_tmp);
        defer serial.close() catch unreachable;

        var actual: [members.len]model.AttemptAdmission = undefined;
        const reconnects = if (case.rerun) store_testing.engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects else 0;
        var count = try admit(&storage, &actual);
        if (case.rerun) {
            try std.testing.expect(store_testing.engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects > reconnects);
            while (count < actual.len) {
                const more = try admit(&storage, actual[count..]);
                try std.testing.expect(more != 0);
                count += more;
            }
        }
        try std.testing.expectEqual(actual.len, count);
        for (actual, sessions[0..members.len]) |many, session| {
            const one = (try serial.admitModelAttempt(.message, .{})).?;
            try std.testing.expectEqualStrings(session.slice(), &many.watch.?.session);
            try std.testing.expectEqualDeep(one.permit, many.permit);
        }
        try std.testing.expectEqualDeep(try store_testing.logicalDigest(&serial, case.rerun), try store_testing.logicalDigest(&storage, case.rerun));
        try store_testing.drainPeerMail(&storage);
        try std.testing.expect((try store_testing.queryU64(&storage, "SELECT obligation_since FROM session WHERE session_ref=?1", .{sessions[root].slice()})) > 11);
        var refs: [sessions.len][]const u8 = undefined;
        for (&sessions, &refs) |*session, *ref| ref.* = session.slice();
        try expectOracleAgrees(&storage, &refs, "after admitting both branches together");
    }

    fn cycle(case: *store_testing.Case) !void {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.legacyStore(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var sessions: Sessions = undefined;
        try seed(&storage, &tmp, &sessions);
        try store_testing.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ sessions[4].slice(), sessions[root].slice() });
        var actual: [members.len]model.AttemptAdmission = undefined;
        try std.testing.expectError(error.CorruptStore, admit(&storage, &actual));
        try std.testing.expect(storage.isFenced());
    }
};

test "model admission oracle matches serial obligations across siblings, both ancestor orders and an independent Session" {
    try store_testing.forEachEngine(TreeAdmission.compare);
}

test "model admission fences a cycle through an ancestor outside the group" {
    try store_testing.forEachEngine(TreeAdmission.cycle);
}

test "every Session's saved obligation is what the recursive statement derives, through a tree's whole life" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const root = try configureTestSession(&storage, "oracle-root");
            const middle = try configureTestSessionAsk(&storage, "oracle-middle");
            const leaf = try configureTestSessionAsk(&storage, "oracle-leaf");
            const apart = try configureTestSession(&storage, "oracle-apart");
            const tree = [_][]const u8{ root.slice(), middle.slice(), leaf.slice(), apart.slice() };
            try store_testing.attach(&storage, root.slice(), middle.slice());
            try store_testing.attach(&storage, middle.slice(), leaf.slice());
            try expectOracleAgrees(&storage, &tree, "with a tree that owes nothing");

            try submitTestMessage(&storage, &tmp, "oracle-first-file", "oracle-first", leaf.slice(), "deep work");
            try expectOracleAgrees(&storage, &tree, "with one queued input at the deepest Session");
            try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE obligation_since IS NOT NULL", .{}));

            try submitTestMessage(&storage, &tmp, "oracle-older-file", "oracle-older", leaf.slice(), "older work");
            try store_testing.exec(&storage, "UPDATE admission SET admitted_at=?1 WHERE command_key=?2", .{ @as(u64, 11), "oracle-older" });
            try refreshFrontierForTesting(&storage, leaf.slice());
            try expectOracleAgrees(&storage, &tree, "with an older second input");

            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try expectOracleAgrees(&storage, &tree, "with an open Turn");
            try settleTwoActionsForTesting(&storage, &tmp, model, "oracle-actions");
            try expectOracleAgrees(&storage, &tree, "with the open Turn's Actions settled");

            var stop = try completeSessionStop("oracle-stop", leaf.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try expectOracleAgrees(&storage, &tree, "with the deepest Session stopped");

            try submitTestMessage(&storage, &tmp, "oracle-middle-file", "oracle-middle-work", middle.slice(), "middle work");
            try refreshFrontiersForTesting(&storage, &.{ leaf.slice(), middle.slice(), root.slice(), apart.slice() });
            try expectOracleAgrees(&storage, &tree, "with work at the Session in the middle");

            try store_testing.exec(&storage, "DELETE FROM session_child WHERE child_ref=?1", .{middle.slice()});
            try store_testing.exec(&storage, "UPDATE session SET parent_ref=NULL,parent_seq=NULL WHERE session_ref=?1", .{middle.slice()});
            try refreshFrontiersForTesting(&storage, &.{ leaf.slice(), middle.slice(), root.slice() });
            try expectOracleAgrees(&storage, &tree, "after the Session in the middle left the tree");
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "obligation projection rejects a cyclic component even alongside a rooted component" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |three_node| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.legacyStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const root = try configureTestSession(&storage, "cycle-root");
                const left = try configureTestSession(&storage, "cycle-left");
                const right = try configureTestSession(&storage, "cycle-right");
                const extra = try configureTestSession(&storage, "cycle-extra");
                try store_testing.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ right.slice(), left.slice() });
                try store_testing.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ if (three_node) extra.slice() else left.slice(), right.slice() });
                if (three_node) try store_testing.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ left.slice(), extra.slice() });
                if (refreshFrontiersForTesting(&storage, &.{ root.slice(), left.slice() })) |_| {
                    return error.TestUnexpectedResult;
                } else |_| {}
                try std.testing.expect(storage.isFenced());
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE obligation_since IS NOT NULL", .{}));
            }
        }
    }.run);
}

test "Session work includes only attached descendants with unfinished work" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Descendant = enum { absent, working, approval, grandchild, finished, standalone, queued, excluded };
            inline for (std.enums.values(Descendant)) |descendant| {
                for ([_]bool{ false, true }) |root_finished| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const root = try configureTestSession(&storage, "tree-root");
                    _ = try expectOneWork(&storage, &tmp, root.slice(), "idle");
                    if (root_finished) {
                        const answer = [_]TestingAnswerPart{.{ .encoded = "root done", .decoded = "root done" }};
                        try answerTestTurn(&storage, &tmp, root.slice(), "tree-root-answer", &answer);
                    }
                    if (descendant != .absent) {
                        const child = try configureTestSessionAsk(&storage, "tree-child");
                        if (descendant != .standalone) try store_testing.attach(&storage, root.slice(), child.slice());
                        const target = if (descendant == .grandchild) grandchild: {
                            const grandchild = try configureTestSession(&storage, "tree-grandchild");
                            try store_testing.attach(&storage, child.slice(), grandchild.slice());
                            break :grandchild grandchild;
                        } else child;
                        if (descendant == .finished) {
                            const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
                            try answerTestTurn(&storage, &tmp, target.slice(), "tree-answer", &answer);
                        } else {
                            try submitTestMessage(&storage, &tmp, "tree-task", "tree-message", target.slice(), "work");
                            if (descendant == .excluded) {
                                var stop = try completeSessionStop("tree-stop", target.slice());
                                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                            } else if (descendant != .queued) {
                                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                                if (descendant == .approval) try settleTwoActionsForTesting(&storage, &tmp, model, "tree-actions");
                            }
                        }
                    }
                    try store_testing.drainPeerMail(&storage);
                    const busy = switch (descendant) {
                        .working, .approval, .grandchild, .queued => true,
                        .absent, .standalone, .excluded, .finished => false,
                    };
                    _ = try expectOneWork(&storage, &tmp, root.slice(), if (descendant == .finished) "pending" else if (busy) "working" else if (root_finished) "finished" else "idle");
                    try std.testing.expect(!storage.isFenced());
                }
            }
        }
    }.run);
}

const LocalChanges = struct {
    pub const Guards = error{SetCountMiss};
    keys: []const change_ring.Id = &.{},
    retire: []const peer.Children.Edge = &.{},
    retirement: peer.Children = .{},

    pub fn step(self: *LocalChanges, r: anytype, ran: u32) !shared_fixtures.TestingAsk {
        if (self.retire.len == 0) {
            try r.reconcileEdges(self.keys);
        } else if (ran == 0) {
            self.retirement.check(r, self.retire);
            return .round;
        } else try self.retirement.apply(r);
        return .commit;
    }

    fn run(storage: *Store, changes: LocalChanges) !void {
        const entry = try store_core.enter(storage.testingLane(), .none);
        defer entry.release();
        var body = changes;
        return entry.finishTransaction(store_core.Ordinary.none, .{}, shared_fixtures.TestingScript(LocalChanges).run(&entry, &body));
    }
};

fn savedTime(storage: *Store, session: []const u8) !u64 {
    return store_testing.queryU64(storage, "SELECT coalesce(obligation_since,0) FROM session WHERE session_ref=?1", .{session});
}

fn deliverSnapshot(storage: *Store, mail: *const peer.Envelope) !void {
    const row = &mail.row;
    try std.testing.expectEqual(.owed, row.kind);
    try std.testing.expectEqualStrings(row.sender_ref.slice(), row.origin_ref.slice());
    try std.testing.expectEqual(row.sender_seq, row.origin_seq);
    try std.testing.expectEqual(row.outbox_id.get(), row.cause_position.get());
    try std.testing.expectEqual(.applied, try storage.receiveEnding(mail, null, .{}));
    try std.testing.expectEqual(.replayed, try storage.receiveEnding(mail, null, .{}));
    try std.testing.expect(try storage.acknowledgeDelivery(mail, .{}));
}

test "owed mail replaces one live edge in id order and forwards exactly the changed parent minimum" {
    try store_testing.forEachEngine(struct {
        const Step = struct {
            child: usize,
            id: u64,
            since: ?u64,
            minimum: ?u64,
            receipt: peer.Receipt = .applied,
            action: enum { deliver, rollback, duplicate, retire, detach, queue_input, delete_parent } = .deliver,
        };

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.legacyStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const root = try configureTestSession(&storage, "owed-root");
            const parent = try configureTestSession(&storage, "owed-parent");
            const children = [_]protocol.Bounded(protocol.max_session_bytes){
                try configureTestSession(&storage, "owed-left"),
                try configureTestSession(&storage, "owed-right"),
                try configureTestSession(&storage, "owed-other"),
            };
            try store_testing.attach(&storage, root.slice(), parent.slice());
            for (&children) |*child| try store_testing.attach(&storage, parent.slice(), child.slice());
            const steps = [_]Step{
                .{ .child = 0, .id = 1, .since = null, .minimum = null },
                .{ .child = 0, .id = 2, .since = 30, .minimum = 30, .action = .rollback },
                .{ .child = 1, .id = 1, .since = 20, .minimum = 20 },
                .{ .child = 0, .id = 3, .since = 10, .minimum = 10 },
                .{ .child = 2, .id = 1, .since = 40, .minimum = 10 },
                .{ .child = 2, .id = 2, .since = null, .minimum = 10 },
                .{ .child = 0, .id = 5, .since = 10, .minimum = 10, .action = .duplicate },
                .{ .child = 0, .id = 4, .since = null, .minimum = 10, .receipt = .replayed },
                .{ .child = 0, .id = 6, .since = 30, .minimum = 20 },
                .{ .child = 1, .id = 2, .since = null, .minimum = 30 },
                .{ .child = 0, .id = 7, .since = null, .minimum = null },
                .{ .child = 1, .id = 3, .since = 5, .minimum = 5 },
                .{ .child = 1, .id = 4, .since = 1, .minimum = null, .receipt = .gone, .action = .retire },
                .{ .child = 0, .id = 8, .since = 30, .minimum = 30 },
                .{ .child = 1, .id = 5, .since = 2, .minimum = 30, .receipt = .gone, .action = .detach },
                .{ .child = 0, .id = 9, .since = 50, .minimum = 15, .action = .queue_input },
                .{ .child = 2, .id = 3, .since = 2, .minimum = null, .receipt = .gone, .action = .delete_parent },
            };
            var prior: ?peer.Envelope = null;
            var last_sent: u64 = 0;
            var ids: [children.len]u64 = @splat(0);
            var times: [children.len]u64 = @splat(0);
            for (steps) |step| {
                errdefer std.debug.print("owed step {any}\n", .{step});
                const child = children[step.child].slice();
                try store_testing.exec(&storage, "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind,since) " ++
                    "SELECT session_ref,birth_id,parent_ref,parent_seq,?2,session_ref,birth_id,99,'owed',nullif(?3,0) FROM session WHERE session_ref=?1", .{ child, step.id, step.since orelse 0 });
                store_core.announce(storage.testingLane(), .peer);
                const mail = (try storage.nextDelivery()).?;
                try std.testing.expectEqual(.owed, mail.row.kind);
                try std.testing.expectEqual(step.since, rsql.Positive.optional(mail.row.since));
                const previous = if (step.action == .delete_parent) 0 else try savedTime(&storage, parent.slice());
                switch (step.action) {
                    .rollback => {
                        try std.testing.expectError(error.InjectedCommitFailure, storage.receiveEnding(&mail, null, .{ .before_commit = true }));
                        try std.testing.expect(storage.isFenced());
                        try storage.close();
                        try store_testing.legacyStore(case, &storage, &tmp, std.testing.io);
                        try std.testing.expect(try storage.readReceipt(&mail) == null);
                        try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE sender_ref=?1", .{parent.slice()}));
                        try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT obligation_since IS NULL FROM session WHERE session_ref=?1", .{parent.slice()}));
                    },
                    .retire => {
                        const edge: peer.Children.Edge = .{ .session = mail.row.target_ref.bytes, .parent_seq = mail.row.target_seq, .child = mail.row.sender_ref, .child_seq = mail.row.sender_seq };
                        var stale_parent = edge;
                        stale_parent.parent_seq += 1;
                        var stale_child = edge;
                        stale_child.child_seq += 1;
                        try LocalChanges.run(&storage, .{ .retire = &.{ stale_parent, stale_child } });
                        try std.testing.expectEqual(previous, try savedTime(&storage, parent.slice()));
                        try LocalChanges.run(&storage, .{ .retire = &.{ edge, edge } });
                        try LocalChanges.run(&storage, .{ .retire = &.{edge} });
                        times[step.child] = 0;
                        try std.testing.expectEqual(0, try savedTime(&storage, parent.slice()));
                        try std.testing.expectEqual(.gone, try storage.receiveEnding(&prior.?, null, .{}));
                        try std.testing.expect(!(try storage.readReceipt(&prior.?)).?.reply.accepted);
                    },
                    .detach => try store_testing.exec(&storage, "DELETE FROM session_child WHERE child_ref=?1", .{child}),
                    .queue_input => {
                        try submitTestMessage(&storage, &tmp, "owed-local", "owed-local", parent.slice(), "work");
                        try store_testing.exec(&storage, "UPDATE admission SET admitted_at=15 WHERE session_ref=?1", .{parent.slice()});
                    },
                    .delete_parent => {
                        try store_testing.handDelete(&storage, "DELETE FROM session WHERE session_ref=?1", .{parent.slice()});
                        try std.testing.expectEqual(.gone, try storage.receiveEnding(&prior.?, null, .{}));
                        try std.testing.expect(!(try storage.readReceipt(&prior.?)).?.reply.accepted);
                    },
                    else => {},
                }
                var observed: store_core.Observed = undefined;
                if (step.receipt == .applied) try storage.observeCommand("owed-parent", null, &observed);
                const position = if (step.receipt == .applied) try store_testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{parent.slice()}) else 0;
                const root_before = try savedTime(&storage, root.slice());
                try std.testing.expectEqual(step.receipt, try storage.receiveEnding(&mail, null, .{}));
                if (step.receipt == .applied) {
                    try storage.observeCommand("owed-parent", observed.full.token.?, &observed);
                    try std.testing.expect(observed == .full);
                    try std.testing.expectEqual(position, try store_testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref=?1", .{parent.slice()}));
                    try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1", .{mail.key.slice()}));
                    ids[step.child] = step.id;
                    times[step.child] = step.since orelse 0;
                    if (step.action == .duplicate) {
                        const duplicate = (try storage.nextDelivery()).?;
                        try std.testing.expect(std.mem.endsWith(u8, duplicate.key.slice(), "/5"));
                        try std.testing.expect(std.mem.endsWith(u8, duplicate.local_key.slice(), "/5"));
                        try std.testing.expectEqual(.replayed, try storage.receiveEnding(&duplicate, null, .{}));
                        try std.testing.expect((try storage.readReceipt(&duplicate)).?.reply.accepted);
                    }
                }
                try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));
                try std.testing.expectEqual(@as(u64, @intFromBool(step.receipt != .gone)), try store_testing.queryU64(&storage, "SELECT answer FROM session_outbox WHERE sender_ref=?1 AND outbox_id=?2", .{ child, step.id }));
                if (step.action != .delete_parent) try std.testing.expectEqual(step.minimum orelse 0, try savedTime(&storage, parent.slice()));
                if (step.action != .detach) try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_child WHERE child_ref=?1 AND coalesce(last_mail_id,0)=?2 AND coalesce(since,0)=?3", .{ child, ids[step.child], times[step.child] }));
                try std.testing.expectEqual(root_before, try savedTime(&storage, root.slice()));
                if (previous != (step.minimum orelse 0)) {
                    const onward = (try storage.nextDelivery()) orelse return error.MissingSnapshot;
                    try std.testing.expect(onward.row.outbox_id.get() > last_sent);
                    last_sent = onward.row.outbox_id.get();
                    try std.testing.expectEqualStrings(parent.slice(), onward.row.sender_ref.slice());
                    try std.testing.expectEqualStrings(root.slice(), onward.target());
                    try std.testing.expectEqual(step.minimum, rsql.Positive.optional(onward.row.since));
                    try deliverSnapshot(&storage, &onward);
                    try std.testing.expectEqual(step.minimum orelse 0, try savedTime(&storage, root.slice()));
                }
                try std.testing.expect(try storage.nextDelivery() == null);
                prior = mail;
            }
        }
    }.run);
}

const TreeSession = protocol.Bounded(protocol.max_session_bytes);

fn configureChild(storage: *Store, parent: TreeSession, key: []const u8) !TreeSession {
    var command: wire_request.ConfigureCommand = .{};
    try command.key.set(key);
    command.configuration = try testingAgentSpec(&.{}, "ask");
    command.configuration.parent.state = .value;
    try command.configuration.parent.value.set(parent.slice());
    return (try storage.configure(&command, .{})).accepted.session;
}

test "seeded trees converge to the recursive obligation oracle after one-hop snapshots drain on each mail transport" {
    try store_testing.forEachEngine(struct {
        const size = 11;

        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |session_mail| try exercise(case, session_mail);
        }

        fn exercise(case: *store_testing.Case, session_mail: bool) !void {
            for ([_]u64{ 0x2e, 0xc10c }) |seed| {
                errdefer std.debug.print("tree seed {d}\n", .{seed});
                var prng = std.Random.DefaultPrng.init(seed);
                const random = prng.random();
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                storage.testing_legacy_mail = !session_mail;
                var sessions: [size]TreeSession = undefined;
                var refs: [size][]const u8 = undefined;
                var keys: [size + 1]change_ring.Id = undefined;
                for (&sessions, 0..) |*session, i| {
                    var buffer: [32]u8 = undefined;
                    const name = try std.fmt.bufPrint(&buffer, "branch-{d}", .{i});
                    session.* = if (i == 0) try configureTestSession(&storage, name) else try configureChild(&storage, sessions[if (i < 4) i - 1 else random.uintLessThan(usize, i)], name);
                    refs[i] = session.slice();
                    keys[i] = refs[i][0..change_ring.id_bytes].*;
                }
                keys[size] = keys[3];
                for (3..size) |i| {
                    var buffer: [32]u8 = undefined;
                    const name = try std.fmt.bufPrint(&buffer, "input-{d}", .{i});
                    try submitTestMessage(&storage, &tmp, name, name, refs[i], name);
                    if (i == 3) try std.testing.expect(try storage.admitNextModelAttempt(.{}) != null);
                }
                var stop = try completeSessionStop("tree-cutoff", refs[size - 1]);
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                try std.testing.expect(try storage.nextDelivery() == null);
                if (session_mail) try store_testing.drainPeerMail(&storage);
                try store_testing.exec(&storage, "UPDATE session SET obligation_since=NULL", .{});
                try store_testing.exec(&storage, "UPDATE session_child SET since=NULL", .{});
                for (0..4) |wave| {
                    for (refs[3..]) |ref| {
                        const time = 10 * (1 + random.uintLessThan(u64, 5));
                        try store_testing.exec(&storage, "UPDATE admission SET admitted_at=?1 WHERE session_ref=?2", .{ time, ref });
                    }
                    random.shuffle(change_ring.Id, &keys);
                    const before = try savedTime(&storage, refs[0]);
                    try LocalChanges.run(&storage, .{ .keys = &keys });
                    try std.testing.expectEqual(before, try savedTime(&storage, refs[0]));
                    if (session_mail) {
                        const delivery = @import("mail.zig");
                        var tree: @import("../domain/tree_mail.zig").Hook = .{};
                        if (wave == 0) try std.testing.expectEqual(size - 4, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL AND kind='owed'", .{}));
                        var passes: usize = 0;
                        while (true) {
                            var driver: delivery.Driver = .{ .storage = &storage };
                            defer driver.queue.deinit(std.testing.allocator);
                            if (try driver.discover() == 0) break;
                            try std.testing.expect(try driver.deliver(&tree, passes == 0, .{}) > 0);
                            passes += 1;
                            try std.testing.expect(passes <= size * size);
                        }
                        try std.testing.expect(try storage.nextDelivery() == null);
                    } else {
                        if (wave == 0) try std.testing.expectEqual(size - 4, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE answer IS NULL", .{}));
                        var delivered: usize = 0;
                        while (try storage.nextDelivery()) |mail| {
                            delivered += 1;
                            try std.testing.expect(delivered <= size * size);
                            try deliverSnapshot(&storage, &mail);
                        }
                    }
                    try expectOracleAgrees(&storage, &refs, "after draining the seeded tree");
                }
            }
        }
    }.run);
}

test "outbox IDs survive outbox deletion and keep new owed mail ahead of the edge watermark" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.legacyStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try configureTestSession(&storage, "owed-parent");
            const child = try configureTestSession(&storage, "owed-child");
            try store_testing.attach(&storage, parent.slice(), child.slice());
            const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
            inline for (.{ "first", "second" }, 1..) |name, id| {
                try answerTestTurn(&storage, &tmp, child.slice(), name, &answer);
                const ending = (try storage.nextDelivery()).?;
                try std.testing.expectEqual(.ending, ending.row.kind);
                try std.testing.expectEqual(id, ending.row.outbox_id.get());
                try std.testing.expectEqualStrings(child.slice(), ending.row.origin_ref.slice());
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE session_ref=?1 AND turn_id=?2", .{ child.slice(), ending.row.cause_position.get() }));
                try store_testing.exec(&storage, "UPDATE session_outbox SET kind='owed',since=?2 WHERE sender_ref=?1", .{ child.slice(), @as(u64, 10 * id) });
                const mail = (try storage.nextDelivery()).?;
                try std.testing.expectEqual(.owed, mail.row.kind);
                try std.testing.expectEqual(.applied, try storage.receiveEnding(&mail, null, .{}));
                try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));
                try std.testing.expectEqual(10 * id, try store_testing.queryU64(&storage, "SELECT since FROM session_child WHERE child_ref=?1", .{child.slice()}));
                try store_testing.handDelete(&storage, "DELETE FROM session_outbox WHERE sender_ref=?1", .{child.slice()});
            }
            const one = try configureTestSession(&storage, "owed-first-target");
            const two = try configureTestSession(&storage, "owed-second-target");
            try store_testing.attach(&storage, child.slice(), one.slice());
            try store_testing.attach(&storage, child.slice(), two.slice());
            var stop = try completeSessionStop("owed-stop", child.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            for (3..5) |id| {
                const next = (try storage.nextDelivery()).?;
                try std.testing.expectEqual(id, next.row.outbox_id.get());
                try store_testing.deliverStop(&storage, &next);
            }
            try std.testing.expectEqual(4, try store_testing.queryU64(&storage, "SELECT outbox_id_mark FROM store_lane WHERE lane=0", .{}));
        }
    }.run);
}

test "a gone Stop retires the deleted child after reopen without losing frozen results" {
    try store_testing.forEachEngine(struct {
        const Scenario = enum { queued, open_turn, ending, sibling };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Scenario)) |scenario| {
                errdefer std.debug.print("deleted child scenario {s}\n", .{@tagName(scenario)});
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                var opened = true;
                defer if (opened) storage.close() catch unreachable;
                const parent = try configureTestSession(&storage, "delete-parent");
                const child = try configureChild(&storage, parent, "delete-child");
                const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
                if (scenario == .ending) {
                    try answerTestTurn(&storage, &tmp, parent.slice(), "parent-answer", &answer);
                    try answerTestTurn(&storage, &tmp, child.slice(), "child-answer", &answer);
                } else {
                    try submitTestMessage(&storage, &tmp, "child-input", "child-message", child.slice(), "work");
                    if (scenario == .open_turn) try std.testing.expect(try storage.admitNextModelAttempt(.{}) != null);
                }
                try store_testing.drainPeerMail(&storage);
                _ = try expectOneWork(&storage, &tmp, parent.slice(), if (scenario == .ending) "pending" else "working");
                const sibling = if (scenario == .sibling) other: {
                    const live = try configureChild(&storage, parent, "keep-child");
                    try submitTestMessage(&storage, &tmp, "other-input", "other-message", live.slice(), "keep working");
                    break :other live;
                } else null;
                try store_testing.drainPeerMail(&storage);
                try store_testing.handDelete(&storage, "DELETE FROM session WHERE session_ref=?1", .{child.slice()});
                try storage.close();
                opened = false;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                opened = true;

                var stop = try completeSessionStop("check-deleted-child", parent.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                try store_testing.drainPeerMail(&storage);
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT retired FROM session_child WHERE child_ref=?1", .{child.slice()}));
                if (sibling) |live| try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT retired FROM session_child WHERE child_ref=?1", .{live.slice()}));
                try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND obligation_since IS NOT NULL", .{parent.slice()}));
                try std.testing.expectError(error.SessionNotFound, store_core.activityPageForTesting(&storage, .{ .session = child }));
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "descendant changes invalidate ancestor tokens without invalidating standalone starters" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Shape = enum { child, grandchild, standalone };
            inline for (std.enums.values(Shape)) |shape| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var create = try completeConfiguration("invalidate-root", "", workspace, "model-a");
                create.configuration.tools = try .of(&.{"start_agent"});
                const root = (try storage.configure(&create, .{})).accepted.session;
                const child = if (shape == .standalone) standalone: {
                    try submitTestMessage(&storage, &tmp, "starter-file", "starter-message", root.slice(), "start independently");
                    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try settleCallsForTesting(&storage, &tmp, model, "starter-call", &.{.{
                        .item_id = "starter-item",
                        .name = "start_agent",
                        .encoded_call_id = "starter-call",
                        .decoded_call_id = "starter-call",
                        .encoded_arguments = "{}",
                        .decoded_arguments = "{}",
                    }});
                    const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                    var spec = try testingAgentSpec(&.{}, "ask");
                    try std.testing.expect(try storage.startAgent(action.binding, root.slice(), "independent work", false, &spec, null, .{}) == .started);
                    const sessions = try TestingListing.read(&storage, &tmp, .{});
                    try std.testing.expectEqual(@as(usize, 2), sessions.count);
                    var agent: protocol.Bounded(protocol.max_session_bytes) = .{};
                    for (sessions.references[0..sessions.count]) |*ref| {
                        if (!std.mem.eql(u8, ref, root.slice())) try agent.set(ref);
                    }
                    var child_stop = try completeSessionStop("starter-child-stop", agent.slice());
                    try std.testing.expect(storage.stopSession(&child_stop, .{}) == .accepted);
                    var root_stop = try completeSessionStop("starter-root-stop", root.slice());
                    try std.testing.expect(storage.stopSession(&root_stop, .{}) == .accepted);
                    break :standalone agent;
                } else try configureTestSession(&storage, "invalidate-child");
                const unrelated = try configureTestSession(&storage, "invalidate-unrelated");
                if (shape != .standalone) try store_testing.attach(&storage, root.slice(), child.slice());
                const target = if (shape == .grandchild) grandchild: {
                    const grandchild = try configureTestSession(&storage, "invalidate-grandchild");
                    try store_testing.attach(&storage, child.slice(), grandchild.slice());
                    break :grandchild grandchild;
                } else child;
                var request: protocol.ActivityPage = .{};
                try request.session.set(root.slice());
                var page: protocol.ActivityFacts = undefined;
                try storage.activityPage(&request, &page);
                var token = page.token.?;
                var listing = try TestingListing.read(&storage, &tmp, .{});
                var observed: store_core.Observed = undefined;
                try storage.observeCommand("invalidate-root", null, &observed);
                var observation_token = observed.full.token.?;
                var unrelated_request: protocol.ActivityPage = .{};
                try unrelated_request.session.set(unrelated.slice());
                var unrelated_page: protocol.ActivityFacts = undefined;
                try storage.activityPage(&unrelated_request, &unrelated_page);
                unrelated_request.since = unrelated_page.token.?;
                unrelated_request.position = unrelated_page.end;

                for (0..3) |phase| {
                    const queued = phase != 2;
                    request.position = page.end;
                    request.since = token;
                    if (queued) {
                        try submitTestMessage(&storage, &tmp, if (phase == 0) "invalidate-file" else "invalidate-more-file", if (phase == 0) "invalidate-message" else "invalidate-more", target.slice(), "queued");
                    } else {
                        var stop = try completeSessionStop("invalidate-stop", target.slice());
                        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    }
                    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE session_ref=?1", .{target.slice()}));
                    try store_testing.drainPeerMail(&storage);
                    const unchanged = shape == .standalone or phase == 1;
                    try storage.activityPage(&request, &page);
                    try std.testing.expectEqual(unchanged, page.not_modified);
                    const kind = if (shape == .standalone) "stopped" else if (queued) "working" else "idle";
                    if (!page.not_modified) try std.testing.expectEqualStrings(kind, @tagName(page.work.work.state));
                    token = page.token.?;
                    try storage.observeCommand("invalidate-root", observation_token, &observed);
                    try std.testing.expectEqual(unchanged, observed == .not_modified);
                    observation_token = if (observed == .full) observed.full.token.? else observed.not_modified;
                    const changed = try TestingListing.read(&storage, &tmp, .{ .since = listing.since });
                    try std.testing.expectEqual(protocol.ListDelta.changed, changed.delta);
                    var expected: [3]change_ring.Id = undefined;
                    var count: usize = 0;
                    expected[count] = target.slice()[0..protocol.session_id_bytes].*;
                    count += 1;
                    if (shape == .standalone or !unchanged) {
                        expected[count] = root.slice()[0..protocol.session_id_bytes].*;
                        count += 1;
                    }
                    if (!unchanged and shape == .grandchild) {
                        expected[count] = child.slice()[0..protocol.session_id_bytes].*;
                        count += 1;
                    }
                    std.mem.sort(change_ring.Id, expected[0..count], {}, testingIdLess);
                    try changed.expectReferences(expected[0..count]);
                    listing = changed;
                    _ = try expectOneWork(&storage, &tmp, root.slice(), kind);
                    var row = try testingListRow(&storage, &tmp, root.slice());
                    defer row.deinit();
                    try std.testing.expectEqualStrings(kind, row.get(&.{ "work", "state", "kind" }).string);
                    try storage.activityPage(&unrelated_request, &unrelated_page);
                    try std.testing.expect(unrelated_page.not_modified);
                    try std.testing.expect(!storage.isFenced());
                }
            }
        }
    }.run);
}

const ObligationEnding = enum { normal, quiet, stopped };

const ObligationRow = struct { configs: u6, sqlite: [:0]const u8, mysql: ?[:0]const u8 = null };

fn obligationConfig(comptime ending: ObligationEnding, comptime multi_hop: bool) u6 {
    const index = @as(usize, @backingInt(ending)) * 2 + @intFromBool(multi_hop);
    return @as(u6, 1) << index;
}

const obligation_shared_sqlite: [:0]const u8 = @embedFile("obligation_seed72.sqlite.sql");
const obligation_shared_mysql: [:0]const u8 = @embedFile("obligation_seed72.mysql.sql");

const obligation_rows = [_]ObligationRow{
    .{ .configs = 0b000001, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-root-answer-key',2,'rtfab1',X'f1c0b97d8be92abdd73b9fb460e552b268760bc17cb853c59a02dbea849c778d',20,NULL,1,'',0,0,2);" },
    .{ .configs = 0b111011, .sqlite = "INSERT INTO session(session_ref,workspace,provider,codec,codec_options,prefix_seal,model,instructions_content_id,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,revision,compaction_trigger,output_reservation,reasoning_effort,label,created_at,next_position,created_seq,workspace_digest,workspace_key,parent_ref) VALUES('rtfab1','/home/user/rui-pr6d','codex','openai-responses/2',NULL,NULL,'model-a',19,2,NULL,1,NULL,1,115200,NULL,'low',NULL,1795456910,6,1,X'4f734373106b18b4300a06683393f27fe72fcb98f82b72cb0a3b98950e714433',1,NULL);" },
    .{ .configs = 0b000010, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-root-answer-key',2,'rtfab1',X'3a5c29521848460944058c8406febcef1f6ee23c04cd275c688041e94a8452a1',20,NULL,1,'',0,0,2);" },
    .{ .configs = 0b000100, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-root-answer-key',2,'rtfab1',X'c0ee535381b533711cbe3a1e33384e7375478a4b0a3ec6a1e097c963dd605b80',20,NULL,1,'',0,0,2);" },
    .{ .configs = 0b000100, .sqlite = "INSERT INTO session(session_ref,workspace,provider,codec,codec_options,prefix_seal,model,instructions_content_id,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,revision,compaction_trigger,output_reservation,reasoning_effort,label,created_at,next_position,created_seq,workspace_digest,workspace_key,parent_ref) VALUES('rtfab1','/home/user/rui-pr6d','codex','openai-responses/2',NULL,NULL,'model-a',19,2,NULL,1,NULL,1,115200,NULL,'low',NULL,1795456910,7,1,X'4f734373106b18b4300a06683393f27fe72fcb98f82b72cb0a3b98950e714433',1,NULL);" },
    .{ .configs = 0b001000, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-root-answer-key',2,'rtfab1',X'84e337d86464e6dbfcec58336139e8fc3f07905fad7441ae344e52781b463af5',20,NULL,1,'',0,0,2);" },
    .{ .configs = 0b010000, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-root-answer-key',2,'rtfab1',X'c563d15c7ac378fb160b3ec73e61358466b6914c7982e6a0d25c2bf2cb72d091',20,NULL,1,'',0,0,2);" },
    .{ .configs = 0b100000, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-root-answer-key',2,'rtfab1',X'f69d40bad02fae7528cec42faaa98170044286fe19eac8b0f66f8e8aff1de821',20,NULL,1,'',0,0,2);" },
    .{ .configs = 0b111111, .sqlite = "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref) VALUES(1,'rtfab1','owed-root-answer-key',20,1,NULL,1795456910,NULL);" },
    .{ .configs = 0b111111, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-root',1,'rtfab1',X'03c6d9134b43b37296b650f5e6234f186b63b8765667fcf4897295de61c9a159',NULL,NULL,1,'',1,1,1);" },
    .{ .configs = 0b111111, .sqlite = "INSERT INTO session_revision(session_ref,revision,command_key,workspace,provider,model,instructions_content_id,instructions_updated,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label,effort_source_revision) VALUES('rtfab1',1,'owed-root','/home/user/rui-pr6d','codex','model-a',19,1,2,NULL,1,NULL,115200,NULL,'low',NULL,1);" },
    .{ .configs = 0b111111, .sqlite = "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at,continuation_operation_id) VALUES(1,'rtfab1',1,1,1,'completed',23,5,1795456910,NULL);" },
    .{ .configs = 0b111111, .sqlite = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at) VALUES('rtfab1',1,2,1,1,1,NULL,NULL,NULL,NULL,NULL,NULL,20,1795456910);" },
    .{ .configs = 0b010101, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-child',1,'chfab3',X'03c6d9134b43b37296b650f5e6234f186b63b8765667fcf4897295de61c9a159',NULL,NULL,1,'',1,1,3);" },
    .{ .configs = 0b010101, .sqlite = "INSERT INTO session(session_ref,workspace,provider,codec,codec_options,prefix_seal,model,instructions_content_id,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,revision,compaction_trigger,output_reservation,reasoning_effort,label,created_at,next_position,created_seq,workspace_digest,workspace_key,parent_ref) VALUES('chfab3','/home/user/rui-pr6d','codex','openai-responses/2',NULL,NULL,'model-a',19,2,NULL,1,NULL,1,115200,NULL,'low',NULL,1795456910,6,2,X'4f734373106b18b4300a06683393f27fe72fcb98f82b72cb0a3b98950e714433',1,'rtfab1');" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-child',1,'chfab3',X'03c6d9134b43b37296b650f5e6234f186b63b8765667fcf4897295de61c9a159',NULL,NULL,1,'',1,1,5);" },
    .{ .configs = 0b100010, .sqlite = "INSERT INTO session(session_ref,workspace,provider,codec,codec_options,prefix_seal,model,instructions_content_id,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,revision,compaction_trigger,output_reservation,reasoning_effort,label,created_at,next_position,created_seq,workspace_digest,workspace_key,parent_ref) VALUES('mdfab2','/home/user/rui-pr6d','codex','openai-responses/2',NULL,NULL,'model-a',19,2,NULL,1,NULL,1,115200,NULL,'low',NULL,1795456910,6,2,X'4f734373106b18b4300a06683393f27fe72fcb98f82b72cb0a3b98950e714433',1,'rtfab1');" },
    .{ .configs = 0b001000, .sqlite = "INSERT INTO session(session_ref,workspace,provider,codec,codec_options,prefix_seal,model,instructions_content_id,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,revision,compaction_trigger,output_reservation,reasoning_effort,label,created_at,next_position,created_seq,workspace_digest,workspace_key,parent_ref) VALUES('mdfab2','/home/user/rui-pr6d','codex','openai-responses/2',NULL,NULL,'model-a',19,2,NULL,1,NULL,1,115200,NULL,'low',NULL,1795456910,7,2,X'4f734373106b18b4300a06683393f27fe72fcb98f82b72cb0a3b98950e714433',1,'rtfab1');" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO session(session_ref,workspace,provider,codec,codec_options,prefix_seal,model,instructions_content_id,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,revision,compaction_trigger,output_reservation,reasoning_effort,label,created_at,next_position,created_seq,workspace_digest,workspace_key,parent_ref) VALUES('chfab3','/home/user/rui-pr6d','codex','openai-responses/2',NULL,NULL,'model-a',19,2,NULL,1,NULL,1,115200,NULL,'low',NULL,1795456910,6,3,X'4f734373106b18b4300a06683393f27fe72fcb98f82b72cb0a3b98950e714433',1,'mdfab2');" },
    .{ .configs = 0b111111, .sqlite = "INSERT INTO session_revision(session_ref,revision,command_key,workspace,provider,model,instructions_content_id,instructions_updated,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label,effort_source_revision) VALUES('chfab3',1,'owed-child','/home/user/rui-pr6d','codex','model-a',19,1,2,NULL,1,NULL,115200,NULL,'low',NULL,1);" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-middle',1,'mdfab2',X'03c6d9134b43b37296b650f5e6234f186b63b8765667fcf4897295de61c9a159',NULL,NULL,1,'',1,1,3);" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO session_revision(session_ref,revision,command_key,workspace,provider,model,instructions_content_id,instructions_updated,tool_set_id,loaded_tool_set_id,permission_mode,output_schema_content_id,compaction_trigger,output_reservation,reasoning_effort,label,effort_source_revision) VALUES('mdfab2',1,'owed-middle','/home/user/rui-pr6d','codex','model-a',19,1,2,NULL,1,NULL,115200,NULL,'low',NULL,1);" },
    .{ .configs = 0b111111, .sqlite = "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,latency_ms,first_event_ms,context_window) VALUES(1,1,'rtfab1',1,1,3,0,115200,0,'low',1,1,0,NULL,NULL,'answer',23,NULL,X'01000000000000',NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,1795456910,NULL,NULL,NULL,2,1,NULL,0,NULL,NULL,NULL,128000);" },
    .{ .configs = 0b111111, .sqlite = "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,description,call_failed) VALUES(1,0,'rtfab1',4,2,23,1,X'39dbe3cba52908fdb3610df812d007a7fc134eea8803b34a97e9aa229d815fae',0,0,22,1,NULL,0);" },
    .{ .configs = 0b000001, .sqlite = "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(25,X'8adb1df89108abd08615623106fec662fc8e745bd790ba2c7bf1791a870e000f',13,1,X'226964223a22616e7377657222');", .mysql = "INSERT INTO content(content_id,digest,byte_length,private) VALUES(25,X'8adb1df89108abd08615623106fec662fc8e745bd790ba2c7bf1791a870e000f',13,1);INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(25,0,X'226964223a22616e7377657222');" },
    .{ .configs = 0b000001, .sqlite = "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(26,X'59d1f617dd0a42308bd85f83787f964356c0a21bc6d52bf1899479788d6751eb',10,0,X'6368696c6420646f6e65');", .mysql = "INSERT INTO content(content_id,digest,byte_length,private) VALUES(26,X'59d1f617dd0a42308bd85f83787f964356c0a21bc6d52bf1899479788d6751eb',10,0);INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(26,0,X'6368696c6420646f6e65');" },
    .{ .configs = 0b010101, .sqlite = "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(24,X'f7c19691de5011347caa8e2afe10f6eea0f89c7cad32f17cba8c6b04b8e1dc19',6,0,X'616e73776572');", .mysql = "INSERT INTO content(content_id,digest,byte_length,private) VALUES(24,X'f7c19691de5011347caa8e2afe10f6eea0f89c7cad32f17cba8c6b04b8e1dc19',6,0);INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(24,0,X'616e73776572');" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(24,X'16d37ad984fb55c19e49a2347fecc8e1b9c5d5df1c6a5ef181a13b3b3f278f00',11,0,X'6d6964646c6520646f6e65');", .mysql = "INSERT INTO content(content_id,digest,byte_length,private) VALUES(24,X'16d37ad984fb55c19e49a2347fecc8e1b9c5d5df1c6a5ef181a13b3b3f278f00',11,0);INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(24,0,X'6d6964646c6520646f6e65');" },
    .{ .configs = 0b000001, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-message',2,'chfab3',X'6ffed68391b56d8a29065cee683554713a1c2bad3c31b276db93672bada9654e',24,NULL,1,'',0,0,4);" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(25,X'f7c19691de5011347caa8e2afe10f6eea0f89c7cad32f17cba8c6b04b8e1dc19',6,0,X'616e73776572');", .mysql = "INSERT INTO content(content_id,digest,byte_length,private) VALUES(25,X'f7c19691de5011347caa8e2afe10f6eea0f89c7cad32f17cba8c6b04b8e1dc19',6,0);INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(25,0,X'616e73776572');" },
    .{ .configs = 0b000010, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-message',2,'chfab3',X'd0cb56374ace90248ce0bf9aa538c8b4a901b72b0401acfca8b3dd823b9e2d47',25,NULL,1,'',0,0,6);" },
    .{ .configs = 0b000100, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-message',2,'chfab3',X'ac9a6b8bcec5708fbda72de5d5eeaedebc0a705031f10461448b218c8236b422',24,NULL,1,'',0,0,4);" },
    .{ .configs = 0b001000, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-message',2,'chfab3',X'1c38ae41433e3b36d8dea1ea688de63bc5812b8630059a482e393a414aa5f8f1',25,NULL,1,'',0,0,6);" },
    .{ .configs = 0b010000, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-message',2,'chfab3',X'e20a611af4f289c543a8693fbd598fcac343d87d316b5b2538dafd10cffe320d',24,NULL,1,'',0,0,4);" },
    .{ .configs = 0b100000, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-message',2,'chfab3',X'6645e41ab3b33c77cbfb50fc9df435ef9ff2c922213097c3671dc5330d961407',25,NULL,1,'',0,0,6);" },
    .{ .configs = 0b010101, .sqlite = "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref) VALUES(2,'chfab3','owed-message',24,1,NULL,1795456910,NULL);" },
    .{ .configs = 0b000010, .sqlite = "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(26,X'8adb1df89108abd08615623106fec662fc8e745bd790ba2c7bf1791a870e000f',13,1,X'226964223a22616e7377657222');", .mysql = "INSERT INTO content(content_id,digest,byte_length,private) VALUES(26,X'8adb1df89108abd08615623106fec662fc8e745bd790ba2c7bf1791a870e000f',13,1);INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(26,0,X'226964223a22616e7377657222');" },
    .{ .configs = 0b000010, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-middle-answer-key',2,'mdfab2',X'2e3275835df52c706828b2349cc40fa0f304fe9c39c69df9bffb039bd95146f3',20,NULL,1,'',0,0,4);" },
    .{ .configs = 0b001000, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-middle-answer-key',2,'mdfab2',X'c85f67e0b129335ee3d261c8168ca5ce6376e509b086d8bb93c267f754059af8',20,NULL,1,'',0,0,4);" },
    .{ .configs = 0b100000, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-middle-answer-key',2,'mdfab2',X'69343bfa976e6a210649785cb789ec122e6235e70c2d5033c5b4e4935af20b69',20,NULL,1,'',0,0,4);" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref) VALUES(2,'mdfab2','owed-middle-answer-key',20,1,NULL,1795456910,NULL);" },
    .{ .configs = 0b000001, .sqlite = "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at,continuation_operation_id) VALUES(2,'chfab3',2,2,2,'completed',26,5,1795456910,NULL);" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at,continuation_operation_id) VALUES(2,'mdfab2',2,2,2,'completed',24,5,1795456910,NULL);" },
    .{ .configs = 0b010100, .sqlite = "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at,continuation_operation_id) VALUES(2,'chfab3',2,2,2,'cancelled',NULL,5,1795456910,NULL);" },
    .{ .configs = 0b000001, .sqlite = "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,latency_ms,first_event_ms,context_window) VALUES(2,2,'chfab3',1,2,3,0,115200,0,'low',1,1,0,NULL,NULL,'answer',26,NULL,X'01000000000000',NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,1795456910,NULL,NULL,NULL,2,1,NULL,0,NULL,NULL,NULL,128000);" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,latency_ms,first_event_ms,context_window) VALUES(2,2,'mdfab2',1,2,3,0,115200,0,'low',1,1,0,NULL,NULL,'answer',24,NULL,X'01000000000000',NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,1795456910,NULL,NULL,NULL,2,1,NULL,0,NULL,NULL,NULL,128000);" },
    .{ .configs = 0b000100, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('rui.core/stop/owed/6',3,'chfab3',X'a254db6dc5dfe005bc920760071eb32d2c2682d5746200145baf47ef3ac8d691',NULL,NULL,1,'',0,0,6);" },
    .{ .configs = 0b001000, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('rui.core/stop/owed/6',3,'chfab3',X'3e889beb744f4b0297b8053a69a58b886b965cc02d3fe96a62f524704cb575fc',NULL,NULL,1,'',0,0,8);" },
    .{ .configs = 0b000100, .sqlite = "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,latency_ms,first_event_ms,context_window) VALUES(2,2,'chfab3',1,2,3,0,115200,0,'low',NULL,1,0,NULL,NULL,'interrupted',NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,'rui.core/stop/owed/6',NULL,NULL,1795456910,NULL,NULL,NULL,2,1,NULL,0,NULL,NULL,NULL,128000);" },
    .{ .configs = 0b000100, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-stop',3,'rtfab1',X'76756a6a224222049f4967f79523cf96fe2b0fedd8fc59d6a24b28b11b52de34',NULL,NULL,1,'',0,0,5);" },
    .{ .configs = 0b001000, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-stop',3,'mdfab2',X'b0f01cb6a22b43e3cea41b9d89f2ddfd4dbbb5fb21e5b228857eb5117e8e2ec1',NULL,NULL,1,'',0,0,7);" },
    .{ .configs = 0b010000, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-stop',3,'chfab3',X'480e7c6ae25129350645fd1216764a2fb27b4ea721c0981e89cbf5f68768fc61',NULL,NULL,1,'',0,0,5);" },
    .{ .configs = 0b100000, .sqlite = "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) VALUES('owed-stop',3,'chfab3',X'77748b76a23e01cd43dc8d98d6d8d554e408dc1df3185c33fb32b742107db4b4',NULL,NULL,1,'',0,0,7);" },
    .{ .configs = 0b010000, .sqlite = "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,latency_ms,first_event_ms,context_window) VALUES(2,2,'chfab3',1,2,3,0,115200,0,'low',NULL,1,0,NULL,NULL,'interrupted',NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,'owed-stop',NULL,NULL,1795456910,NULL,NULL,NULL,2,1,NULL,0,NULL,NULL,NULL,128000);" },
    .{ .configs = 0b000001, .sqlite = "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,description,call_failed) VALUES(2,0,'chfab3',4,2,26,1,X'f7c19691de5011347caa8e2afe10f6eea0f89c7cad32f17cba8c6b04b8e1dc19',0,0,25,1,NULL,0);" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,description,call_failed) VALUES(2,0,'mdfab2',4,2,24,1,X'39dbe3cba52908fdb3610df812d007a7fc134eea8803b34a97e9aa229d815fae',0,0,22,1,NULL,0);" },
    .{ .configs = 0b000010, .sqlite = "INSERT INTO content(content_id,digest,byte_length,private,payload) VALUES(27,X'59d1f617dd0a42308bd85f83787f964356c0a21bc6d52bf1899479788d6751eb',10,0,X'6368696c6420646f6e65');", .mysql = "INSERT INTO content(content_id,digest,byte_length,private) VALUES(27,X'59d1f617dd0a42308bd85f83787f964356c0a21bc6d52bf1899479788d6751eb',10,0);INSERT INTO content_chunk(content_id,chunk_index,bytes) VALUES(27,0,X'6368696c6420646f6e65');" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref) VALUES(3,'chfab3','owed-message',25,1,NULL,1795456910,NULL);" },
    .{ .configs = 0b000010, .sqlite = "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at,continuation_operation_id) VALUES(3,'chfab3',3,3,3,'completed',27,5,1795456910,NULL);" },
    .{ .configs = 0b101000, .sqlite = "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at,continuation_operation_id) VALUES(3,'chfab3',3,3,3,'cancelled',NULL,5,1795456910,NULL);" },
    .{ .configs = 0b000010, .sqlite = "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,latency_ms,first_event_ms,context_window) VALUES(3,3,'chfab3',1,3,3,0,115200,0,'low',1,1,0,NULL,NULL,'answer',27,NULL,X'01000000000000',NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,1795456910,NULL,NULL,NULL,2,1,NULL,0,NULL,NULL,NULL,128000);" },
    .{ .configs = 0b001000, .sqlite = "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,latency_ms,first_event_ms,context_window) VALUES(3,3,'chfab3',1,3,3,0,115200,0,'low',NULL,1,0,NULL,NULL,'interrupted',NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,'rui.core/stop/owed/6',NULL,NULL,1795456910,NULL,NULL,NULL,2,1,NULL,0,NULL,NULL,NULL,128000);" },
    .{ .configs = 0b100000, .sqlite = "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override,latency_ms,first_event_ms,context_window) VALUES(3,3,'chfab3',1,3,3,0,115200,0,'low',NULL,1,0,NULL,NULL,'interrupted',NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,'owed-stop',NULL,NULL,1795456910,NULL,NULL,NULL,2,1,NULL,0,NULL,NULL,NULL,128000);" },
    .{ .configs = 0b000010, .sqlite = "INSERT INTO model_output_item(operation_id,item_ordinal,session_ref,session_position,item_kind,message_content_id,attempt_ordinal,item_id_digest,replay_omits_reasoning_text,phase,extras_content_id,part_count,description,call_failed) VALUES(3,0,'chfab3',4,2,27,1,X'f7c19691de5011347caa8e2afe10f6eea0f89c7cad32f17cba8c6b04b8e1dc19',0,0,26,1,NULL,0);" },
    .{ .configs = 0b111111, .sqlite = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at) VALUES('rtfab1',2,4,3,1,NULL,NULL,NULL,NULL,NULL,1,0,23,1795456910);" },
    .{ .configs = 0b111111, .sqlite = "INSERT INTO model_output_part(operation_id,item_ordinal,part_ordinal,part_array,part_kind,text_length,text_content_id,extras_content_id) VALUES(1,0,0,1,1,9,NULL,21);" },
    .{ .configs = 0b010101, .sqlite = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at) VALUES('chfab3',1,2,1,2,2,NULL,NULL,NULL,NULL,NULL,NULL,24,1795456910);" },
    .{ .configs = 0b000001, .sqlite = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at) VALUES('chfab3',2,4,3,2,NULL,NULL,NULL,NULL,NULL,2,0,26,1795456910);" },
    .{ .configs = 0b000001, .sqlite = "INSERT INTO model_output_part(operation_id,item_ordinal,part_ordinal,part_array,part_kind,text_length,text_content_id,extras_content_id) VALUES(2,0,0,1,1,10,NULL,21);" },
    .{ .configs = 0b010101, .sqlite = "INSERT INTO session_forward(forward_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at,message_delivered,suppress_message) VALUES(2,'rtfab1','chfab3',2,2,NULL,0,NULL,0,0);" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at) VALUES('chfab3',1,2,1,3,3,NULL,NULL,NULL,NULL,NULL,NULL,25,1795456910);" },
    .{ .configs = 0b000010, .sqlite = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at) VALUES('chfab3',2,4,3,3,NULL,NULL,NULL,NULL,NULL,3,0,27,1795456910);" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at) VALUES('mdfab2',1,2,1,2,2,NULL,NULL,NULL,NULL,NULL,NULL,20,1795456910);" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO conversation_entry(session_ref,entry_ordinal,session_position,entry_kind,turn_id,source_admission_id,source_revision,source_catalog_position,source_skill_admission_id,source_skill_position,source_operation_id,source_item_ordinal,content_id,recorded_at) VALUES('mdfab2',2,4,3,2,NULL,NULL,NULL,NULL,NULL,2,0,24,1795456910);" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO model_output_part(operation_id,item_ordinal,part_ordinal,part_array,part_kind,text_length,text_content_id,extras_content_id) VALUES(2,0,0,1,1,11,NULL,21);" },
    .{ .configs = 0b000010, .sqlite = "INSERT INTO model_output_part(operation_id,item_ordinal,part_ordinal,part_array,part_kind,text_length,text_content_id,extras_content_id) VALUES(3,0,0,1,1,10,NULL,21);" },
    .{ .configs = 0b101010, .sqlite = "INSERT INTO session_forward(forward_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at,message_delivered,suppress_message) VALUES(3,'mdfab2','chfab3',2,3,NULL,0,NULL,0,0);" },
    .{ .configs = 0b000100, .sqlite = "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused) VALUES('owed-stop','rtfab1',NULL,6,1,1795456910,0);" },
    .{ .configs = 0b000100, .sqlite = "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused) VALUES('rui.core/stop/owed/6','chfab3',2,4,2,1795456910,1);" },
    .{ .configs = 0b000100, .sqlite = "INSERT INTO session_stop_owed(child_ref,cause_ref,cause_position,settled) VALUES('chfab3','rtfab1',6,1);" },
    .{ .configs = 0b001000, .sqlite = "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused) VALUES('owed-stop','mdfab2',NULL,6,2,1795456910,0);" },
    .{ .configs = 0b001000, .sqlite = "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused) VALUES('rui.core/stop/owed/6','chfab3',3,4,3,1795456910,1);" },
    .{ .configs = 0b001000, .sqlite = "INSERT INTO session_stop_owed(child_ref,cause_ref,cause_position,settled) VALUES('chfab3','mdfab2',6,1);" },
    .{ .configs = 0b010000, .sqlite = "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused) VALUES('owed-stop','chfab3',2,4,2,1795456910,0);" },
    .{ .configs = 0b100000, .sqlite = "INSERT INTO session_stop(command_key,session_ref,selected_turn_id,position,admission_cutoff,stopped_at,parent_caused) VALUES('owed-stop','chfab3',3,4,3,1795456910,0);" },
    .{ .configs = 0b111111, .sqlite = "UPDATE message_admission SET turn_id=1 WHERE admission_id=1;" },
    .{ .configs = 0b010101, .sqlite = "UPDATE message_admission SET turn_id=2 WHERE admission_id=2;" },
    .{ .configs = 0b101010, .sqlite = "UPDATE message_admission SET turn_id=2 WHERE admission_id=2;" },
    .{ .configs = 0b101010, .sqlite = "UPDATE message_admission SET turn_id=3 WHERE admission_id=3;" },
};

const obligation_forwarded_rows = [_]ObligationRow{
    .{ .configs = 0b000001, .sqlite = "UPDATE session SET next_position=7 WHERE session_ref='rtfab1';" },
    .{ .configs = 0b000001, .sqlite = "UPDATE session_forward SET position=6,delivered_at=1795456910 WHERE forward_id=2;" },
    .{ .configs = 0b000010, .sqlite = "UPDATE session SET next_position=7 WHERE session_ref='mdfab2';" },
    .{ .configs = 0b000010, .sqlite = "UPDATE session SET next_position=7 WHERE session_ref='rtfab1';" },
    .{ .configs = 0b000010, .sqlite = "UPDATE session_forward SET position=6,delivered_at=1795456910 WHERE forward_id=3;" },
    .{ .configs = 0b000010, .sqlite = "INSERT INTO session_forward(forward_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at,message_delivered,suppress_message) VALUES(4,'rtfab1','chfab3',2,3,6,0,1795456910,NULL,0);" },
    .{ .configs = 0b000100, .sqlite = "UPDATE session SET next_position=8 WHERE session_ref='rtfab1';" },
    .{ .configs = 0b000100, .sqlite = "UPDATE session_forward SET position=7,delivered_at=1795456910 WHERE forward_id=2;" },
    .{ .configs = 0b001000, .sqlite = "UPDATE session SET next_position=8 WHERE session_ref='mdfab2';" },
    .{ .configs = 0b001000, .sqlite = "UPDATE session SET next_position=7 WHERE session_ref='rtfab1';" },
    .{ .configs = 0b001000, .sqlite = "UPDATE session_forward SET position=7,delivered_at=1795456910 WHERE forward_id=3;" },
    .{ .configs = 0b001000, .sqlite = "INSERT INTO session_forward(forward_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at,message_delivered,suppress_message) VALUES(4,'rtfab1','chfab3',2,3,6,0,1795456910,NULL,0);" },
    .{ .configs = 0b010000, .sqlite = "UPDATE session SET next_position=7 WHERE session_ref='rtfab1';" },
    .{ .configs = 0b010000, .sqlite = "UPDATE session_forward SET position=6,delivered_at=1795456910 WHERE forward_id=2;" },
    .{ .configs = 0b100000, .sqlite = "UPDATE session SET next_position=7 WHERE session_ref='mdfab2';" },
    .{ .configs = 0b100000, .sqlite = "UPDATE session SET next_position=7 WHERE session_ref='rtfab1';" },
    .{ .configs = 0b100000, .sqlite = "UPDATE session_forward SET position=6,delivered_at=1795456910 WHERE forward_id=3;" },
    .{ .configs = 0b100000, .sqlite = "INSERT INTO session_forward(forward_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at,message_delivered,suppress_message) VALUES(4,'rtfab1','chfab3',2,3,6,0,1795456910,NULL,0);" },
};

fn obligationText(comptime rows: []const ObligationRow, comptime engine: store_testing.Engine, comptime bit: u6) [:0]const u8 {
    @setEvalBranchQuota(4_000_000);
    comptime {
        var text: [:0]const u8 = "";
        for (rows) |row| {
            if (row.configs & bit != 0) text = text ++ (if (engine == .mysql) row.mysql orelse row.sqlite else row.sqlite);
        }
        return text;
    }
}

pub fn obligationStart72(comptime ending: ObligationEnding, comptime multi_hop: bool) history.Start {
    @setEvalBranchQuota(4_000_000);
    const bit = comptime obligationConfig(ending, multi_hop);
    const sqlite = comptime obligation_shared_sqlite ++ obligationText(&obligation_rows, .sqlite, bit);
    const mysql = comptime obligation_shared_mysql ++ obligationText(&obligation_rows, .mysql, bit);
    return .{ .format = 72, .sql = .{ .per_engine = .{ .sqlite = sqlite, .mysql = mysql } }, .baseline_rows = false };
}

pub fn obligationForwardedStart72(comptime ending: ObligationEnding, comptime multi_hop: bool) history.Start {
    @setEvalBranchQuota(4_000_000);
    const bit = comptime obligationConfig(ending, multi_hop);
    const sqlite = comptime obligation_shared_sqlite ++ obligationText(&obligation_rows, .sqlite, bit) ++ obligationText(&obligation_forwarded_rows, .sqlite, bit);
    const mysql = comptime obligation_shared_mysql ++ obligationText(&obligation_rows, .mysql, bit) ++ obligationText(&obligation_forwarded_rows, .mysql, bit);
    return .{ .format = 72, .sql = .{ .per_engine = .{ .sqlite = sqlite, .mysql = mysql } }, .baseline_rows = false };
}

test "obligation frontier spans a normal ending's atomic receipt and migrated partial receipt" {
    try store_testing.forEachEngine(ObligationFrontier(.normal).run);
}

test "obligation frontier spans a quiet ending's atomic receipt and migrated partial receipt" {
    try store_testing.forEachEngine(ObligationFrontier(.quiet).run);
}

test "obligation frontier spans a stopped ending's atomic receipt and migrated partial receipt" {
    try store_testing.forEachEngine(ObligationFrontier(.stopped).run);
}

fn ObligationFrontier(comptime ending: ObligationEnding) type {
    return struct {
        fn run(engine: *store_testing.Case) !void {
            inline for ([_]bool{ false, true }) |multi_hop| {
                inline for (.{ false, true }) |positioned| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    const start = comptime if (positioned) obligationForwardedStart72(ending, multi_hop) else obligationStart72(ending, multi_hop);
                    try history.openAt(engine, &storage, &tmp, std.testing.io, &start);
                    defer storage.close() catch unreachable;
                    try checkReceipt(&storage, &tmp, multi_hop, positioned);
                }
            }
        }

        fn checkReceipt(storage: *Store, tmp: *std.testing.TmpDir, comptime multi_hop: bool, comptime positioned: bool) !void {
            const root = try protocol.Bounded(protocol.max_session_bytes).from("rtfab1");
            const middle = try protocol.Bounded(protocol.max_session_bytes).from("mdfab2");
            const parent = if (multi_hop) middle else root;
            const child = try protocol.Bounded(protocol.max_session_bytes).from("chfab3");
            const own_turn: u64 = 1;
            const model_turn: u64 = if (multi_hop) 3 else 2;
            const baseline_end: u64 = 5;
            const between = try store_core.activityPageForTesting(storage, .{ .session = root, .position = baseline_end, .kinds = if (ending == .quiet) .initOne(.turn_ended) else .full });
            if (!positioned) try std.testing.expectEqual(@as(usize, 0), between.count);
            const pending = if (ending == .quiet) "finished" else "working";
            if (ending == .quiet) {
                try std.testing.expect(between.work.work.state == .finished);
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(storage, "SELECT count(*) FROM session WHERE obligation_since IS NOT NULL", .{}));
            } else {
                try std.testing.expect(between.work.work.state == .working);
                try std.testing.expectEqual(own_turn, between.work.work.turn.?);
            }
            _ = try expectOneWork(storage, tmp, root.slice(), pending);
            try store_testing.drainPeerMail(storage);
            if (multi_hop and !positioned) try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM session_mail WHERE target_ref=?1 AND kind='event' AND delivered=1", .{root.slice()}));
            try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM session_inbox WHERE source_id=?1 AND kind='ending' AND target_ref=?2", .{ model_turn, parent.slice() }));
            const landed = try store_core.activityPageForTesting(storage, .{ .session = root, .position = baseline_end, .kinds = .initOne(.turn_ended) });
            try std.testing.expectEqual(@as(usize, 1), landed.count);
            try std.testing.expectEqualStrings(child.slice(), landed.items[0].value.turn_ended.session.slice());
            if (ending == .quiet) {
                _ = try expectOneWork(storage, tmp, root.slice(), "finished");
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(storage, "SELECT count(*) FROM session WHERE obligation_since IS NOT NULL", .{}));
            } else {
                _ = try expectOneWork(storage, tmp, root.slice(), if (multi_hop) "working" else "pending");
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) FROM turn WHERE turn_id=?1 AND session_ref=?2 AND outcome_code IS NULL", .{ next.turn_id, parent.slice() }));
                _ = try expectOneWork(storage, tmp, root.slice(), "working");
                const working = try store_core.activityPageForTesting(storage, .{ .session = root });
                if (multi_hop) try std.testing.expectEqual(own_turn, working.work.work.turn.?) else try std.testing.expect(own_turn != working.work.work.turn.?);
            }
            try std.testing.expect(!storage.isFenced());
        }
    };
}

test "obligation frontier preserves eligible admission times when clocks step backward" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const root = try configureTestSession(&storage, "seed-root");
            const child = try configureTestSession(&storage, "seed-child");
            try store_testing.attach(&storage, root.slice(), child.slice());
            try submitTestMessage(&storage, &tmp, "seed-first-file", "seed-first", child.slice(), "first");
            try submitTestMessage(&storage, &tmp, "seed-later-file", "seed-later", child.slice(), "later");
            try store_testing.exec(&storage, "UPDATE admission SET admitted_at=17 WHERE command_key='seed-first'", .{});
            try store_testing.exec(&storage, "UPDATE admission SET admitted_at=9 WHERE command_key='seed-later'", .{});
            try refreshFrontierForTesting(&storage, child.slice());
            try expectSeed(&storage, root.slice(), 9);
            var stop = try completeSessionStop("seed-stop", child.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try expectSeed(&storage, root.slice(), null);
            try submitTestMessage(&storage, &tmp, "seed-after-file", "seed-after", child.slice(), "after stop");
            try store_testing.exec(&storage, "UPDATE admission SET admitted_at=23 WHERE command_key='seed-after'", .{});
            try refreshFrontierForTesting(&storage, child.slice());
            try expectSeed(&storage, root.slice(), 23);
            try std.testing.expect(try storage.admitNextModelAttempt(.{}) != null);
            try refreshFrontierForTesting(&storage, child.slice());
            try expectSeed(&storage, root.slice(), 23);
        }

        fn expectSeed(storage: *Store, root: []const u8, expected: ?u64) !void {
            try store_testing.drainPeerMail(storage);
            const entry = try store_core.enter(storage.testingLane(), .none);
            defer entry.release();
            var a: reads_domain.ReadAccess = .open(&entry);
            defer a.deinit();
            var works = [_]report_domain.WorkRead{.{ .session = root }};
            try report_domain.readWorks(&a, &works);
            try std.testing.expectEqual(expected, works[0].inputs.owed_since);
        }
    }.run);
}

test "idle attachments invalidate direct parent Activity and all creator list rows" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const root = try configureTestSession(&storage, "attach-root");
            _ = try configureTestSession(&storage, "attach-unrelated");
            var parent = root;
            var chain: [change_ring.Touched.max + 2]change_ring.Id = undefined;
            chain[0] = root.slice()[0..change_ring.id_bytes].*;
            for (2..chain.len + 1) |count| {
                var request: protocol.ActivityPage = .{};
                try request.session.set(root.slice());
                var page: protocol.ActivityFacts = undefined;
                try storage.activityPage(&request, &page);
                const before = page.token.?;
                const listing = try TestingListing.read(&storage, &tmp, .{});
                var key: [32]u8 = undefined;
                var command: wire_request.ConfigureCommand = .{};
                try command.key.set(try std.fmt.bufPrint(&key, "attach-{d}", .{count}));
                command.configuration = try testingAgentSpec(&.{}, "ask");
                command.configuration.parent.state = .value;
                try command.configuration.parent.value.set(parent.slice());
                parent = (try storage.configure(&command, .{})).accepted.session;
                chain[count - 1] = parent.slice()[0..change_ring.id_bytes].*;
                request.position = page.end;
                request.since = before;
                try storage.activityPage(&request, &page);
                try std.testing.expectEqual(count > 2, page.not_modified);
                if (!page.not_modified) try std.testing.expect(page.work.work.state == .idle);
                var changed = try TestingListing.read(&storage, &tmp, .{ .since = listing.since });
                {
                    std.mem.sort(change_ring.Id, chain[0..count], {}, testingIdLess);
                    var remaining = chain[0..count];
                    while (true) {
                        try std.testing.expectEqual(protocol.ListDelta.changed, changed.delta);
                        const size = @min(remaining.len, protocol.session_list_page_size);
                        try changed.expectReferences(remaining[0..size]);
                        remaining = remaining[size..];
                        const next = changed.next orelse break;
                        try std.testing.expect(remaining.len != 0);
                        changed = try TestingListing.read(&storage, &tmp, next);
                    }
                    try std.testing.expectEqual(0, remaining.len);
                }
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "a stop that selected no Turn decides work only through the input it excluded" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "no-turn-stop-config");
            const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
            try answerTestTurn(&storage, &tmp, session.slice(), "no-turn-stop-answer", &answer);

            var idle_stop = try completeSessionStop("no-turn-stop-idle", session.slice());
            try std.testing.expect(storage.stopSession(&idle_stop, .{}) == .accepted);
            _ = try expectOneWork(&storage, &tmp, session.slice(), "finished");

            try submitTestMessage(&storage, &tmp, "no-turn-stop-file", "no-turn-stop-queued", session.slice(), "queued");
            var effective = try completeSessionStop("no-turn-stop-effective", session.slice());
            try std.testing.expect(storage.stopSession(&effective, .{}) == .accepted);
            const stopped_at = try store_testing.queryU64(&storage, "SELECT stopped_at FROM command WHERE command_key='no-turn-stop-effective'", .{});
            try std.testing.expectEqual(stopped_at, try expectOneWork(&storage, &tmp, session.slice(), "stopped"));
            var later = try completeSessionStop("no-turn-stop-later", session.slice());
            try std.testing.expect(storage.stopSession(&later, .{}) == .accepted);
            try std.testing.expectEqual(stopped_at, try expectOneWork(&storage, &tmp, session.slice(), "stopped"));

            try submitTestMessage(&storage, &tmp, "no-turn-stop-next-file", "no-turn-stop-next", session.slice(), "next");
            _ = try expectOneWork(&storage, &tmp, session.slice(), "pending");
            _ = (try storage.admitNextModelAttempt(.{})).?;
            _ = try expectOneWork(&storage, &tmp, session.slice(), "working");
        }
    }.run);
}

test "creation Stop cleanup skips pending births in mixed batches through installation and abort" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |abort| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.legacyStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const create = try @import("creation.zig").postConfigure(&storage);
                const pending: peer.Children.Edge = .{
                    .session = create.row.sender_ref.bytes,
                    .parent_seq = create.row.sender_seq,
                    .child = create.row.target_ref,
                    .child_seq = create.row.target_seq,
                };
                const prior = try configureTestSession(&storage, "prior");
                try store_testing.attach(&storage, &pending.session, prior.slice());
                var other = pending;
                other.child = try .from(prior.slice());
                other.child_seq = try store_testing.queryU64(&storage, "SELECT birth_id FROM session WHERE session_ref=?1", .{prior.slice()});
                try store_testing.exec(&storage, "UPDATE session_child SET last_mail_id=41 WHERE child_ref=?1", .{prior.slice()});
                try LocalChanges.run(&storage, .{ .retire = &.{ pending, other, pending, other } });
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_child WHERE child_ref=?1 AND retired=1 AND since IS NULL AND last_mail_id=41", .{prior.slice()}));
                try expectPending(&storage, &create);
                if (abort) {
                    const key = try @import("../domain/command.zig").CreateIdentity.mailKey(&create);
                    try std.testing.expectEqual(.aborted, storage.abortCreate(key, .{}));
                } else try std.testing.expectEqual(.applied, storage.receiveCreateMail(&create, .{}));
                try LocalChanges.run(&storage, .{ .retire = &.{pending} });
                try expectPending(&storage, &create);
                try std.testing.expect(try storage.acknowledgeDelivery(&create, .{}));
                try std.testing.expectEqual(@intFromBool(abort), try store_testing.queryU64(&storage, "SELECT retired FROM session_child WHERE child_ref=?1 AND child_seq=?2", .{ create.target(), create.row.target_seq }));
            }
        }

        fn expectPending(storage: *Store, create: *const peer.Envelope) !void {
            try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM session_child WHERE child_ref=?1 AND child_seq=?2 AND retired=0 AND since IS NULL", .{ create.target(), create.row.target_seq }));
        }
    }.run);
}
