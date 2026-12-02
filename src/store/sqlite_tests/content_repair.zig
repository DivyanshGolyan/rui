const std = @import("std");
const Store = @import("../Store.zig").Store;
const store_testing = @import("../testing.zig");
const configureTestSession = store_testing.configureTestSession;
const submitTestMessage = store_testing.submitTestMessage;
const testingStore = store_testing.testingSqliteStore;

fn sessionInstructions(storage: *Store, session: []const u8) !u64 {
    return store_testing.sqlite_only.queryU64(storage, "SELECT instructions_content_id FROM session WHERE session_ref=?1", .{session});
}

fn deleteContent(storage: *Store, content_id: u64) !void {
    try store_testing.sqlite_only.withoutForeignKeys(storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
}

// The restored row holds the marker bytes and the byte length the marker was written with.
fn expectMarker(storage: *Store, content_id: u64) !void {
    var buffer: [48]u8 = undefined;
    const marker = try std.fmt.bufPrint(&buffer, "[removed content {d}]", .{content_id});
    const matches = try store_testing.sqlite_only.queryU64(storage, "SELECT count(*) FROM content WHERE content_id=?1 AND byte_length=?2 AND payload=CAST(?3 AS BLOB)", .{ content_id, @as(u64, @intCast(marker.len)), marker });
    try std.testing.expectEqual(@as(u64, 1), matches);
}

fn contentRows(storage: *Store) !u64 {
    return store_testing.sqlite_only.queryU64(storage, "SELECT count(*) FROM content", .{});
}

test "open restores a referenced content row that was lost, with a plain-text marker" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    const session = try configureTestSession(&storage, "content-repair-a");
    const lost = try sessionInstructions(&storage, session.slice());
    try deleteContent(&storage, lost);
    try storage.close();

    var reopened: Store = undefined;
    try testingStore(&reopened, &tmp, std.testing.io);
    defer reopened.close() catch unreachable;
    try expectMarker(&reopened, lost);
    try std.testing.expect(!reopened.isFenced());
}

test "open restores every lost content row that a reference still names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    const session = try configureTestSession(&storage, "content-repair-b");
    const instructions = try sessionInstructions(&storage, session.slice());
    const description = try store_testing.sqlite_only.queryU64(&storage, "SELECT min(description_content_id) FROM tool_record", .{});
    try std.testing.expect(instructions != description);
    try deleteContent(&storage, instructions);
    try deleteContent(&storage, description);
    try storage.close();

    var reopened: Store = undefined;
    try testingStore(&reopened, &tmp, std.testing.io);
    defer reopened.close() catch unreachable;
    try expectMarker(&reopened, instructions);
    try expectMarker(&reopened, description);
}

test "a reopen after the highest referenced content row was lost never reuses its id" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    const session = try configureTestSession(&storage, "content-repair-c");
    const high = try sessionInstructions(&storage, session.slice());
    try std.testing.expectEqual(high, try store_testing.sqlite_only.queryU64(&storage, "SELECT max(content_id) FROM content", .{}));
    try deleteContent(&storage, high);
    try storage.close();

    var reopened: Store = undefined;
    try testingStore(&reopened, &tmp, std.testing.io);
    defer reopened.close() catch unreachable;
    try expectMarker(&reopened, high);
    try submitTestMessage(&reopened, &tmp, "content-repair-c-input", "content-repair-c-input", session.slice(), "after repair");
    const highest = try store_testing.sqlite_only.queryU64(&reopened, "SELECT max(content_id) FROM content", .{});
    try std.testing.expect(highest > high);
}

test "a reopen with nothing lost adds no content rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    _ = try configureTestSession(&storage, "content-repair-d");
    const before = try contentRows(&storage);
    try storage.close();

    var reopened: Store = undefined;
    try testingStore(&reopened, &tmp, std.testing.io);
    defer reopened.close() catch unreachable;
    try std.testing.expectEqual(before, try contentRows(&reopened));
}
