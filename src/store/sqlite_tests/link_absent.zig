const tests = @import("../tests.zig");
const std = @import("std");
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

const answer_item = "{\"type\":\"message\",\"id\":\"link-absent-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"preserved answer\"}]}";

fn nextWork(storage: *Store) !?action_domain.CoreWork {
    return storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true });
}

// Foreign keys stay off after the delete: the rows that still name the gone Session are what a plain Store holds, and
// a strict test Store would refuse the Host's later writes to them.
fn deleteSessionRow(storage: *Store, session: []const u8) !void {
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
    try store_testing.sqlite_only.exec(storage, "DELETE FROM session WHERE session_ref=?1", .{session});
}

fn settleChildAnswer(storage: *Store, tmp: *std.testing.TmpDir, child: []const u8) !void {
    try submitTestMessage(storage, tmp, "link-absent-input", "link-absent-input", child, "answer");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try settleItemsForTesting(storage, tmp, model, &.{answer_item}, "preserved answer");
}

test "a pending forward to a gone target is never picked" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const parent = try configureTestSession(&storage, "link-absent-forward-parent");
    const child = try configureTestSession(&storage, "link-absent-forward-child");
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ parent.slice(), child.slice() });
    try settleChildAnswer(&storage, &tmp, child.slice());
    const ending = (try nextWork(&storage)).?.ending;
    try std.testing.expect(try storage.deliverChildEnding(ending.turn_id, .{}));
    const forward = (try nextWork(&storage)).?.forward;
    try deleteSessionRow(&storage, parent.slice());
    try std.testing.expectEqual(@as(?action_domain.CoreWork, null), try nextWork(&storage));
    try std.testing.expect(!try storage.deliverSessionForward(forward, .{}));
    try std.testing.expectEqual(false, storage.isFenced());
}

test "a child ending owed to a gone parent settles nothing and never fences" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const parent = try configureTestSession(&storage, "link-absent-ending-parent");
    const child = try configureTestSession(&storage, "link-absent-ending-child");
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ parent.slice(), child.slice() });
    try settleChildAnswer(&storage, &tmp, child.slice());
    const ending = (try nextWork(&storage)).?.ending;
    try deleteSessionRow(&storage, parent.slice());
    try std.testing.expectEqual(@as(?action_domain.CoreWork, null), try nextWork(&storage));
    try std.testing.expect(!try storage.deliverChildEnding(ending.turn_id, .{}));
    try std.testing.expectEqual(@as(?action_domain.CoreWork, null), try nextWork(&storage));
    try std.testing.expectEqual(false, storage.isFenced());
}

test "an owed stop of a gone child is skipped and later core work runs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const parent = try configureTestSession(&storage, "link-absent-skip-parent");
    const first = try configureTestSession(&storage, "link-absent-skip-first");
    const second = try configureTestSession(&storage, "link-absent-skip-second");
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ parent.slice(), first.slice() });
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ parent.slice(), second.slice() });
    var stop = try completeSessionStop("link-absent-skip-stop", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    const picked = (try nextWork(&storage)).?.stop;
    const later = if (std.mem.eql(u8, picked.session.slice(), first.slice())) second else first;
    try deleteSessionRow(&storage, picked.session.slice());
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
    const parent = try configureTestSession(&storage, "link-absent-cause-parent");
    const child = try configureTestSession(&storage, "link-absent-cause-child");
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ parent.slice(), child.slice() });
    var stop = try completeSessionStop("link-absent-cause-stop", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    try deleteSessionRow(&storage, parent.slice());
    const owed = (try nextWork(&storage)).?.stop;
    try std.testing.expectEqualStrings(child.slice(), owed.session.slice());
    var child_stop = try completeSessionStop(owed.key.slice(), owed.session.slice());
    const reply = storage.stopOwedSession(&child_stop, .{});
    try std.testing.expectEqualStrings("accepted", @tagName(reply));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.sqlite_only.queryU64(&storage, "SELECT settled FROM session_stop_owed WHERE child_ref=?1", .{child.slice()}));
    try std.testing.expectEqual(@as(?action_domain.CoreWork, null), try nextWork(&storage));
    try std.testing.expectEqual(false, storage.isFenced());
}

test "a Turn ending under a gone parent queues no forward" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const parent = try configureTestSession(&storage, "link-absent-turn-parent");
    const child = try configureTestSession(&storage, "link-absent-turn-child");
    try store_testing.sqlite_only.exec(&storage, "UPDATE session SET parent_ref=?1 WHERE session_ref=?2", .{ parent.slice(), child.slice() });
    try submitTestMessage(&storage, &tmp, "link-absent-turn-input", "link-absent-turn-input", child.slice(), "answer");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try deleteSessionRow(&storage, parent.slice());
    try settleItemsForTesting(&storage, &tmp, model, &.{answer_item}, "preserved answer");
    try std.testing.expectEqual(@as(u64, 0), try store_testing.sqlite_only.queryU64(&storage, "SELECT count(*) FROM session_forward", .{}));
    try std.testing.expectEqual(@as(?action_domain.CoreWork, null), try nextWork(&storage));
    try std.testing.expectEqual(false, storage.isFenced());
}
