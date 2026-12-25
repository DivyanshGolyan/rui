const std = @import("std");
const store_sources = @import("store_sources");

test "the Store prepares only typed statements, its transaction control and test fixtures" {
    const source = store_sources.file("engine/Sqlite.zig").source;
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, source, "sqlite3_" ++ "prepare"));
    const callers = [_][]const u8{ "controlStatement", "cachedTyped", "fixtureStatement" };
    var calls = std.mem.splitSequence(u8, source, "cachedStatic" ++ "(self, ");
    var before = calls.first();
    var found: usize = 0;
    while (calls.next()) |rest| : (found += 1) {
        const name_start = std.mem.lastIndexOf(u8, before, "fn ").? + 3;
        const name = before[name_start .. name_start + std.mem.indexOfScalar(u8, before[name_start..], '(').?];
        var allowed = false;
        for (callers) |caller| allowed = allowed or std.mem.eql(u8, name, caller);
        if (!allowed) std.debug.print("cachedStatic called from {s}\n", .{name});
        try std.testing.expect(allowed);
        before = rest;
    }
    try std.testing.expectEqual(callers.len, found);
    var execs = std.mem.splitSequence(u8, source, "sqlite.exec" ++ "(database.?, ");
    _ = execs.first();
    while (execs.next()) |rest| {
        const allowed = std.mem.startsWith(u8, rest, "\"PRAGMA ") or std.mem.startsWith(u8, rest, "cache_size") or
            std.mem.startsWith(u8, rest, "if (options.cache_spill) \"PRAGMA ") or std.mem.startsWith(u8, rest, "comptime portable(");
        try std.testing.expect(allowed);
    }
}

test "content is written and entries go unnamed only where the Store allows it" {
    for (store_sources.production) |file| {
        if (std.mem.eql(u8, file.name, "transition.zig")) continue;
        if (!std.mem.eql(u8, file.name, "access.zig")) try std.testing.expect(std.mem.indexOf(u8, file.source, "Access" ++ "On") == null);
        try std.testing.expect(std.mem.indexOf(u8, file.source, "enter(lane, " ++ "null") == null);
        try std.testing.expect(std.mem.indexOf(u8, file.source, "apply(lane, " ++ "null") == null);
        if (std.mem.eql(u8, file.name, "domain/content.zig")) continue;
        try std.testing.expect(std.mem.indexOf(u8, file.source, ".writeContent" ++ "(") == null);
        try std.testing.expect(std.mem.indexOf(u8, file.source, ".contentSink" ++ "(") == null);
    }
}
