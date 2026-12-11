const tests = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const action_domain = @import("../domain/action.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const store_testing = @import("../testing.zig");
const sqlite = @import("../sqlite.zig");
const completeSessionStop = tests.completeSessionStop;
const configureTestSession = store_testing.configureTestSession;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const submitTestMessage = store_testing.submitTestMessage;
const testingStore = store_testing.testingSqliteStore;
const expectOnlyForwardsThenIdle = @import("../sqlite_tests.zig").expectOnlyForwardsThenIdle;

const answer_item = "{\"type\":\"message\",\"id\":\"inbox-gone-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"preserved answer\"}]}";

fn nextWork(storage: *Store) !?action_domain.CoreWork {
    return storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true });
}

fn deleteSessionRow(storage: *Store, session: []const u8) !void {
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
    try store_testing.sqlite_only.exec(storage, "DELETE FROM session WHERE session_ref=?1", .{session});
}

fn settleChildAnswer(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8, child: []const u8) !void {
    try submitTestMessage(storage, tmp, key, key, child, "answer");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try settleItemsForTesting(storage, tmp, model, &.{answer_item}, "preserved answer");
}

const ForwardKind = enum { approval, ending };
const GoneEnd = enum { none, target, child, both };
const Deletion = enum { before_pick, after_pick };
const SessionRef = protocol.Bounded(protocol.max_session_bytes);
const LinkPair = struct { parent: SessionRef, child: SessionRef };

fn forwardPair(storage: *Store, tmp: *std.testing.TmpDir, kind: ForwardKind, comptime name: []const u8) !LinkPair {
    const pair: LinkPair = .{
        .parent = try configureTestSession(storage, name ++ "-parent"),
        .child = switch (kind) {
            .approval => try tests.configureTestSessionAsk(storage, name ++ "-child"),
            .ending => try configureTestSession(storage, name ++ "-child"),
        },
    };
    try store_testing.sqlite_only.exec(storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ pair.parent.slice(), pair.child.slice() });
    switch (kind) {
        .approval => {
            try submitTestMessage(storage, tmp, name ++ "-input", name ++ "-input", pair.child.slice(), "propose");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try tests.settleTwoActionsForTesting(storage, tmp, model, name ++ "-calls");
        },
        .ending => try settleChildAnswer(storage, tmp, name ++ "-input", pair.child.slice()),
    }
    return pair;
}

fn deliverEndings(storage: *Store) !void {
    while (try nextWork(storage)) |work| {
        if (work != .ending) return;
        try std.testing.expect(!work.ending.gone);
        try std.testing.expect(try storage.deliverChildEnding(work.ending.turn_id, .{}));
    }
}

fn goneSignalsFrom(storage: *Store, source: []const u8) !u64 {
    return store_testing.sqlite_only.queryU64(storage, "SELECT count(*) FROM session_inbox WHERE source_ref=?1 AND applied_at<>0 AND outcome='gone'", .{source});
}

fn unplacedForwardsFrom(storage: *Store, child: []const u8) !u64 {
    return store_testing.sqlite_only.queryU64(storage, "SELECT count(*) FROM session_inbox WHERE source_ref=?1 AND kind IN ('approval','ending') AND position IS NULL AND applied_at=0", .{child});
}

test "a forward with a gone endpoint is closed as gone once and later forwards run" {
    for (std.enums.values(ForwardKind)) |kind| for (std.enums.values(GoneEnd)) |gone| for (std.enums.values(Deletion)) |deletion| {
        errdefer std.debug.print("kind={s} gone={s} deletion={s}\n", .{ @tagName(kind), @tagName(gone), @tagName(deletion) });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const absent = try forwardPair(&storage, &tmp, kind, "inbox-gone-a");
        const present = try forwardPair(&storage, &tmp, kind, "inbox-gone-b");
        try deliverEndings(&storage);
        const absent_forwards = try unplacedForwardsFrom(&storage, absent.child.slice());
        try std.testing.expect(absent_forwards > 0);
        const picked: ?u64 = if (deletion == .after_pick) (try nextWork(&storage)).?.forward else null;
        if (gone == .target or gone == .both) try deleteSessionRow(&storage, absent.parent.slice());
        if (gone == .child or gone == .both) try deleteSessionRow(&storage, absent.child.slice());
        if (picked) |forward| try std.testing.expect(try storage.deliverSessionForward(forward, .{}));
        try expectOnlyForwardsThenIdle(&storage);
        try std.testing.expectEqual(@as(u64, 0), try unplacedForwardsFrom(&storage, present.child.slice()));
        try std.testing.expectEqual(@as(u64, 0), try unplacedForwardsFrom(&storage, absent.child.slice()));
        try std.testing.expectEqual(@as(u64, 0), try goneSignalsFrom(&storage, present.child.slice()));
        try std.testing.expectEqual(if (gone == .none) 0 else absent_forwards, try goneSignalsFrom(&storage, absent.child.slice()));
        try std.testing.expectEqual(false, storage.isFenced());
    };
}

test "a child ending owed to a gone parent is closed as gone and never fences" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const parent = try configureTestSession(&storage, "inbox-gone-ending-parent");
    const child = try configureTestSession(&storage, "inbox-gone-ending-child");
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ parent.slice(), child.slice() });
    try settleChildAnswer(&storage, &tmp, "inbox-gone-input", child.slice());
    const ending = (try nextWork(&storage)).?.ending;
    try std.testing.expect(!ending.gone);
    try deleteSessionRow(&storage, parent.slice());
    const gone = (try nextWork(&storage)).?.ending;
    try std.testing.expect(gone.gone);
    try std.testing.expectEqual(ending.inbox_id, gone.inbox_id);
    try std.testing.expect(try storage.deliverSessionForward(gone.inbox_id, .{}));
    try std.testing.expectEqual(@as(u64, 1), try goneSignalsFrom(&storage, child.slice()));
    try std.testing.expect(!try storage.deliverChildEnding(ending.turn_id, .{}));
    try std.testing.expectEqual(@as(?action_domain.CoreWork, null), try nextWork(&storage));
    try std.testing.expectEqual(false, storage.isFenced());
}

test "an owed stop of a gone child is closed as gone and later core work runs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const parent = try configureTestSession(&storage, "inbox-gone-skip-parent");
    const first = try configureTestSession(&storage, "inbox-gone-skip-first");
    const second = try configureTestSession(&storage, "inbox-gone-skip-second");
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ parent.slice(), first.slice() });
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ parent.slice(), second.slice() });
    var stop = try completeSessionStop("inbox-gone-skip-stop", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    const picked = (try nextWork(&storage)).?.stop;
    const later = if (std.mem.eql(u8, picked.session.slice(), first.slice())) second else first;
    try deleteSessionRow(&storage, picked.session.slice());
    const gone = (try nextWork(&storage)).?.stop;
    try std.testing.expectEqualStrings(picked.session.slice(), gone.session.slice());
    var gone_stop = try completeSessionStop(gone.key.slice(), gone.session.slice());
    try std.testing.expectEqualStrings("rejected", @tagName(storage.stopOwedSession(&gone_stop, .{})));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE target_ref=?1 AND kind='stop' AND outcome='gone'", .{picked.session.slice()}));
    const next = (try nextWork(&storage)).?.stop;
    try std.testing.expectEqualStrings(later.slice(), next.session.slice());
    var later_stop = try completeSessionStop(next.key.slice(), next.session.slice());
    try std.testing.expect(storage.stopOwedSession(&later_stop, .{}) == .accepted);
    try std.testing.expectEqual(@as(?action_domain.CoreWork, null), try nextWork(&storage));
    try std.testing.expectEqual(false, storage.isFenced());
}

test "an owed stop whose cause is gone still stops the child" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const parent = try configureTestSession(&storage, "inbox-gone-cause-parent");
    const child = try configureTestSession(&storage, "inbox-gone-cause-child");
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ parent.slice(), child.slice() });
    var stop = try completeSessionStop("inbox-gone-cause-stop", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    try deleteSessionRow(&storage, parent.slice());
    const owed = (try nextWork(&storage)).?.stop;
    try std.testing.expectEqualStrings(child.slice(), owed.session.slice());
    var child_stop = try completeSessionStop(owed.key.slice(), owed.session.slice());
    const reply = storage.stopOwedSession(&child_stop, .{});
    try std.testing.expectEqualStrings("accepted", @tagName(reply));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT applied_at<>0 FROM session_inbox WHERE target_ref=?1 AND kind='stop'", .{child.slice()}));
    try std.testing.expectEqual(@as(?action_domain.CoreWork, null), try nextWork(&storage));
    try std.testing.expectEqual(false, storage.isFenced());
}

test "a Turn ending under a gone parent queues no forward" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const parent = try configureTestSession(&storage, "inbox-gone-turn-parent");
    const child = try configureTestSession(&storage, "inbox-gone-turn-child");
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ parent.slice(), child.slice() });
    try submitTestMessage(&storage, &tmp, "inbox-gone-turn-input", "inbox-gone-turn-input", child.slice(), "answer");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try deleteSessionRow(&storage, parent.slice());
    try settleItemsForTesting(&storage, &tmp, model, &.{answer_item}, "preserved answer");
    try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_inbox", .{}));
    try std.testing.expectEqual(@as(?action_domain.CoreWork, null), try nextWork(&storage));
    try std.testing.expectEqual(false, storage.isFenced());
}

fn obligationOf(storage: *Store, session: []const u8) !u64 {
    return store_testing.sqlite_only.queryU64(storage, "SELECT coalesce(obligation_since,0) FROM session WHERE session_ref=?1", .{session});
}

test "a pending forward from a gone child no longer holds its target's obligation" {
    for (std.enums.values(ForwardKind)) |kind| {
        errdefer std.debug.print("kind={s}\n", .{@tagName(kind)});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const pair = try forwardPair(&storage, &tmp, kind, "inbox-gone-owed");
        try tests.refreshFrontierForTesting(&storage, pair.parent.slice());
        try std.testing.expect(try obligationOf(&storage, pair.parent.slice()) > 0);
        try deleteSessionRow(&storage, pair.child.slice());
        try tests.refreshFrontierForTesting(&storage, pair.parent.slice());
        try std.testing.expectEqual(@as(u64, 0), try obligationOf(&storage, pair.parent.slice()));
        try std.testing.expectEqual(false, storage.isFenced());
    }
}

test "a delivered forward from a gone child stays in its target's feed" {
    for (std.enums.values(ForwardKind)) |kind| {
        errdefer std.debug.print("kind={s}\n", .{@tagName(kind)});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const pair = try forwardPair(&storage, &tmp, kind, "inbox-gone-feed");
        try deliverEndings(&storage);
        try expectOnlyForwardsThenIdle(&storage);
        const before = try store_core.activityPageForTesting(&storage, .{ .session = pair.parent });
        try deleteSessionRow(&storage, pair.child.slice());
        const after = try store_core.activityPageForTesting(&storage, .{ .session = pair.parent });
        try std.testing.expect(before.count > 0);
        try std.testing.expectEqual(before.count, after.count);
        try std.testing.expectEqual(false, storage.isFenced());
    }
}
