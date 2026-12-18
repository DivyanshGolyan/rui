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
    try store_testing.attach(storage, pair.parent.slice(), pair.child.slice());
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

test "mail to a gone parent completes while a missing origin leaves frozen Activity available" {
    for (std.enums.values(ForwardKind)) |kind| for ([_]bool{ true, false }) |gone_parent| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const pair = try forwardPair(&storage, &tmp, kind, "gone");
        try deleteSessionRow(&storage, if (gone_parent) pair.parent.slice() else pair.child.slice());
        try store_testing.drainPeerMail(&storage);
        try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE delivered IS NULL", .{}));
        const expected: u64 = if (gone_parent) 0 else if (kind == .ending) 1 else 2;
        try std.testing.expectEqual(expected, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE frame_content_id IS NOT NULL", .{}));
        try std.testing.expect(!storage.isFenced());
    };
}

test "a pending stop whose cause is gone still stops the child" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const parent = try configureTestSession(&storage, "inbox-gone-cause-parent");
    const child = try configureTestSession(&storage, "inbox-gone-cause-child");
    try store_testing.attach(&storage, parent.slice(), child.slice());
    var stop = try completeSessionStop("inbox-gone-cause-stop", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    try deleteSessionRow(&storage, parent.slice());
    try store_testing.drainPeerMail(&storage);
    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE session_ref=?1 AND parent_caused=1", .{child.slice()}));
    try std.testing.expectEqual(@as(?action_domain.CoreWork, null), try nextWork(&storage));
    try std.testing.expectEqual(false, storage.isFenced());
}

fn obligationOf(storage: *Store, session: []const u8) !u64 {
    return store_testing.sqlite_only.queryU64(storage, "SELECT coalesce(obligation_since,0) FROM session WHERE session_ref=?1", .{session});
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
        try store_testing.drainPeerMail(&storage);
        const before = try store_core.activityPageForTesting(&storage, .{ .session = pair.parent });
        try deleteSessionRow(&storage, pair.child.slice());
        const after = try store_core.activityPageForTesting(&storage, .{ .session = pair.parent });
        try std.testing.expect(before.count > 0);
        try std.testing.expectEqual(before.count, after.count);
        try std.testing.expectEqual(false, storage.isFenced());
    }
}

test "queued approvals precede the quiet ending and do not keep the parent owing after Turn closure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const pair = try forwardPair(&storage, &tmp, .approval, "approval-quiet");
    const hop = @import("../tests/mail.zig").hop;
    var tree: @import("../domain/tree_mail.zig").Hook = .{};
    try hop(&storage, pair.child.slice(), pair.parent.slice(), &tree, false);
    try std.testing.expect(try obligationOf(&storage, pair.parent.slice()) > 0);
    const stop = try completeSessionStop("approval-quiet-stop", pair.parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    try hop(&storage, pair.parent.slice(), pair.child.slice(), &tree, false);
    try std.testing.expectEqual(2, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE kind='approval' AND outbox_id < (SELECT min(outbox_id) FROM session_mail WHERE kind='ending')", .{}));
    try store_testing.drainPeerMail(&storage);
    try std.testing.expectEqual(0, try obligationOf(&storage, pair.parent.slice()));
    try std.testing.expectEqual(3, try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE position IS NOT NULL", .{}));
}
