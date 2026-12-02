const tests = @import("../tests.zig");
const std = @import("std");
const sqlite = @import("../sqlite.zig");
const Store = @import("../Store.zig").Store;
const store_testing = @import("../testing.zig");
const testingStore = store_testing.testingSqliteStore;

// Settles one bash call in a new bypass Session, so its Action is authorized and waiting to run.
fn settleBashCall(storage: *Store, tmp: *std.testing.TmpDir, comptime name: []const u8) !void {
    const session = try tests.configureTestSessionWithMode(storage, name, "bypass");
    try store_testing.submitTestMessage(storage, tmp, name ++ "-message", name ++ "-message", session.slice(), "run Bash");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = [_]tests.TestingCall{.{
        .item_id = name ++ "-item",
        .name = "bash",
        .encoded_call_id = name ++ "-call",
        .decoded_call_id = name ++ "-call",
        .encoded_arguments = "{\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
        .decoded_arguments = "{\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}",
    }};
    try tests.settleCallsForTesting(storage, tmp, model, name ++ "-calls", &calls);
}

test "a call whose name content is gone never runs as bash" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    try settleBashCall(&storage, &tmp, "content-gone-first");
    try settleBashCall(&storage, &tmp, "content-gone-second");
    const first = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation", .{});
    const second = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation", .{});
    try std.testing.expect(first < second);

    // Foreign keys stay off so the call keeps naming a content row that does not exist, as a database team's delete would leave it.
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
    try store_testing.sqlite_only.exec(&storage, "UPDATE model_tool_call SET name_content_id=999999 WHERE operation_id=(SELECT parent_operation_id FROM action_operation WHERE action_id=?1)", .{first});

    const admitted = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
    try std.testing.expectEqual(second, admitted.action_id);
    try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
    try std.testing.expect(!storage.isFenced());
}

test "an attempted call whose name content is gone recovers without Bash wording" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    try settleBashCall(&storage, &tmp, "content-gone-attempted");
    const action = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding.action_id;

    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
    try store_testing.sqlite_only.exec(&storage, "UPDATE model_tool_call SET name_content_id=999999 WHERE operation_id=(SELECT parent_operation_id FROM action_operation WHERE action_id=?1)", .{action});

    try std.testing.expect(try storage.recoverOneUncertainAction(@import("../domain/action.zig").ActiveOperationFilter.empty()));
    try std.testing.expect(!try storage.recoverOneUncertainAction(@import("../domain/action.zig").ActiveOperationFilter.empty()));
    const text = "The Host stopped while this Action was running, and its tool is no longer known. It was not automatically repeated.";
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND c.digest=?2", .{ action, store_testing.Blob{ .bytes = &@import("../../protocol.zig").contentDigest(text) } }));
    try std.testing.expect(!storage.isFenced());
}
