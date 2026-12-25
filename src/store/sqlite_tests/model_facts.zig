const std = @import("std");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const catalog = @import("../../model_catalog.zig");
const sqlite = @import("../sqlite.zig");
const store_testing = @import("../testing.zig");
const testingStore = store_testing.testingSqliteStore;

test "runtime catalog read failures never fall back and fence only engine failure" {
    const need: catalog.Selection = .{ .providers = &.{"openai"} };
    for ([_]bool{ false, true }) |saved| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try testingStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        if (saved) try storage.saveModelFacts(&.{.{ .id = "read-kept", .context_window = 100, .efforts = .{}, .provider = "openai" }}, null, null);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        sqlite.testing_fail_next_insert = true;
        defer sqlite.testing_fail_next_insert = false;
        try std.testing.expectError(error.OutOfMemory, storage.readModelCatalog(arena.allocator(), need));
        try std.testing.expect(!sqlite.testing_fail_next_insert);
        try std.testing.expect(!storage.isFenced());
        const selected = try storage.readModelCatalog(arena.allocator(), need);
        if (saved) {
            try std.testing.expectEqual(@as(usize, 1), selected.len);
            try std.testing.expectEqualStrings("read-kept", selected[0].id);
        } else try std.testing.expectEqualDeep(catalog.forProvider(catalog.shipped, "openai"), selected);
        const cache = &store_testing.engineOf(storage.testingLane()).sqlite.statements;
        const selected_sql = for (cache.slots) |slot| {
            if (slot.sql) |sql| if (std.mem.indexOf(u8, std.mem.span(sql), "LEFT JOIN provider_model_fact") != null) break sql;
        } else return error.TestUnexpectedResult;
        cache.remove(selected_sql);
        try store_testing.sqliteExec(storage.sqliteDatabase(), "DROP TABLE provider_model_fact", .{});
        try std.testing.expectError(error.StatementPrepareFailed, storage.readModelCatalog(arena.allocator(), need));
        try std.testing.expect(storage.isFenced());
        try std.testing.expectError(error.MultiLaneDispatchUnavailable, storage.readModelCatalog(arena.allocator(), need));
    }
}

test "model catalog save releases its pager working set before leaving the queue" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    _ = sqlite.c.sqlite3_db_release_memory(storage.sqliteDatabase());
    const baseline_cache = (try storage.diagnostic()).sqlite.cache_used_bytes.?;
    var ids: [1024][64]u8 = undefined;
    var facts: [ids.len]catalog.Entry = undefined;
    for (&facts, &ids, 0..) |*fact, *id, index| {
        @memset(id, 'a');
        _ = try std.fmt.bufPrint(id, "catalog-{d:0>4}", .{index});
        fact.* = .{ .id = id, .context_window = 123, .efforts = .{}, .provider = "openai" };
    }
    try storage.saveModelFacts(&facts, "\"one\"", null);
    try std.testing.expectEqual(baseline_cache, (try storage.diagnostic()).sqlite.cache_used_bytes.?);
    try std.testing.expectEqual(@as(?u32, 123), (try storage.modelFact(facts[999].key())).?.context_window);
    try storage.saveModelFacts(&facts, "\"two\"", null);
    try std.testing.expectEqual(baseline_cache, (try storage.diagnostic()).sqlite.cache_used_bytes.?);
    try std.testing.expectEqual(@as(u64, 2), (try storage.readModelCatalogSource()).?.generation);
}
