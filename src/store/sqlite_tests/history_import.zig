const std = @import("std");
const protocol = @import("../../protocol.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const history_import = @import("../domain/history_import.zig");
const store_testing = @import("../testing.zig");

const pi_durable_release = "1.6.0";
const source: history_import.Source = .{ .system = "pi-durable", .version = pi_durable_release, .id = "maps/conversation-1" };

fn configure(storage: *Store, key: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    return store_testing.configureTestSession(storage, key);
}

fn begun(answer: history_import.BeginAnswer) !history_import.Begun {
    return switch (answer) {
        .begun => |found| found,
        .refused => error.TestUnexpectedRefusal,
    };
}

fn importBindsOneFreshSessionPerSource(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configure(&storage, "import-fresh");
    const other = try configure(&storage, "import-other");

    const first = try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{}));
    try std.testing.expectEqual(history_import.Begun{ .import_id = first.import_id, .next_ordinal = 0, .sealed = false }, first);
    try std.testing.expectEqual(first, try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{})));

    var upgraded = source;
    upgraded.version = "pi-durable-next";
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .source_format_changed }, try storage.beginHistoryImport(session.slice(), upgraded, 1, .{}));
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .source_format_changed }, try storage.beginHistoryImport(session.slice(), source, 2, .{}));
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .source_in_other_session }, try storage.beginHistoryImport(other.slice(), source, 1, .{}));
    var second_source = source;
    second_source.id = "maps/conversation-2";
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .session_holds_other_source }, try storage.beginHistoryImport(session.slice(), second_source, 1, .{}));
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .session_not_found }, try storage.beginHistoryImport("zzzzzz", second_source, 1, .{}));

    try std.testing.expectEqual(history_import.SealAnswer{ .count_mismatch = .{ .landed = 0 } }, try storage.sealHistoryImport(first.import_id, 3, .{}));
    try std.testing.expectEqual(history_import.SealAnswer.sealed, try storage.sealHistoryImport(first.import_id, 0, .{}));
    try std.testing.expectEqual(history_import.SealAnswer.sealed, try storage.sealHistoryImport(first.import_id, 0, .{}));
    try std.testing.expectEqual(history_import.SealAnswer.import_not_found, try storage.sealHistoryImport(first.import_id + 1, 0, .{}));
    try std.testing.expectEqual(history_import.Begun{ .import_id = first.import_id, .next_ordinal = 0, .sealed = true }, try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{})));
}

test "an import binds one fresh Session per source, resumes there and seals once every item landed" {
    try store_testing.forEachEngine(importBindsOneFreshSessionPerSource);
}

test "a Session that has taken input refuses an import" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(&.{ .engine = .sqlite }, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configure(&storage, "import-used");
    try store_testing.submitTestMessage(&storage, &tmp, "import-used", "import-used-message", session.slice(), "hello");
    try std.testing.expectEqual(history_import.BeginAnswer{ .refused = .session_not_fresh }, try storage.beginHistoryImport(session.slice(), source, 1, .{}));
}

fn sessionTakesMessagesOnlyOnceItsImportIsSealed(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try configure(&storage, "import-busy");
    const import = try begun(try storage.beginHistoryImport(session.slice(), source, 1, .{}));

    const file = try tmp.dir.createFile(std.testing.io, "import-busy-message", .{ .read = true });
    try file.writeStreamingAll(std.testing.io, "hello");
    try file.sync(std.testing.io);
    var early = try store_testing.completeMessage("import-busy-message", session.slice(), file, "hello");
    defer early.removeTemporaryContent(std.testing.io) catch unreachable;
    const refused = storage.submitMessageWithModel(&early, null, .{});
    try std.testing.expect(refused == .rejected);
    try std.testing.expectEqual(protocol.MessageRejection.session_importing, refused.rejected.code);

    try std.testing.expect(try storage.sealHistoryImport(import.import_id, 0, .{}) == .sealed);
    try store_testing.submitTestMessage(&storage, &tmp, "import-busy-later", "import-busy-later", session.slice(), "hello");
}

test "a Session refuses Messages while its import runs and takes them once it is sealed" {
    try store_testing.forEachEngine(sessionTakesMessagesOnlyOnceItsImportIsSealed);
}
