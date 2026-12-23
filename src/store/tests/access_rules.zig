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

test "Store entry points queue and fence only through canonical access" {
    const access = store_sources.file("access.zig");
    const content = store_sources.file("domain/content.zig");
    const runner = store_sources.file("transition.zig");
    const unit = store_sources.file("unit.zig");
    const held_to_production_rules = store_sources.production ++ [_]store_sources.File{
        store_sources.file("column_rules_tests.zig"),
        store_sources.file("rule_probe_tests.zig"),
    };
    for (store_sources.production ++ store_sources.tests) |file| {
        if (std.mem.eql(u8, file.name, access.name) or std.mem.eql(u8, file.name, unit.name)) continue;
        const source = file.source;
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, source, at, "Access" ++ "(")) |index| : (at = index + 1) {
            if (index > 0 and (std.ascii.isAlphanumeric(source[index - 1]) or source[index - 1] == '_')) continue;
            const mode = source[index + "Access".len + 1 ..];
            if (std.mem.startsWith(u8, mode, ".read,") or std.mem.startsWith(u8, mode, ".survey,")) continue;
            std.debug.print("an Access opened outside the transition runner: {s}\n", .{source[index..][0..@min(48, source.len - index)]});
            return error.WriterOutsideRunner;
        }
    }
    var locks: usize = 0;
    var inbox_locks: usize = 0;
    var fence_stores: usize = 0;
    var fence_loads: usize = 0;
    var entered: usize = 0;
    for (held_to_production_rules) |file| {
        const source = file.source;
        if (!std.mem.eql(u8, file.name, content.name) and !std.mem.eql(u8, file.name, runner.name)) {
            try std.testing.expect(std.mem.indexOf(u8, source, ".writeContent" ++ "(") == null);
            try std.testing.expect(std.mem.indexOf(u8, source, ".contentSink" ++ "(") == null);
        }
        const inbox = if (std.mem.eql(u8, file.name, "Store.zig")) std.mem.count(u8, source, "inbox.mutex.lock" ++ "Uncancelable(") else 0;
        inbox_locks += inbox;
        inbox_locks += std.mem.count(u8, source, "inbox.mutex.tryLock" ++ "(");
        locks += std.mem.count(u8, source, "mutex.lock" ++ "Uncancelable(") - inbox;
        fence_stores += std.mem.count(u8, source, "fenced.store" ++ "(true");
        fence_loads += std.mem.count(u8, source, "fenced.load" ++ "(");
        const enter = "enter" ++ "(lane, ";
        if (std.mem.eql(u8, file.name, "lane_unit.zig")) {
            const count = std.mem.count(u8, source, enter);
            try std.testing.expectEqual(4, count);
            inline for (.{ "b", "retry", "s", "a" }, .{ "b.entry.finish(", "retry.entry.finish(", "s.entry.finish(", "window.finishRead(a.entry, " }) |owner, finish| {
                try std.testing.expectEqual(1, std.mem.count(u8, source, finish));
                try std.testing.expectEqual(1, std.mem.count(u8, source, owner ++ ".entry.release()"));
            }
            continue;
        }
        if (std.mem.eql(u8, file.name, "Store.zig")) {
            const read = source[std.mem.indexOf(u8, source, "pub const LaneLoan = struct {").?..];
            const owner = read[0..std.mem.indexOf(u8, read, "\n    };").?];
            inline for (.{ "pre.entry = try Entry.forSession(lane, ", "pre.entry.finishSessionRead(error{}", "pre.entry.finishSessionRead(error{OutOfMemory}", "pre.entry.release()" }) |step| {
                try std.testing.expectEqual(1, std.mem.count(u8, owner, step));
            }
        }
        inline for (.{ enter, "Entry.forSession" ++ "(lane, " }) |acquire| {
            var entries = std.mem.splitSequence(u8, source, acquire);
            _ = entries.next();
            while (entries.next()) |rest| : (entered += 1) {
                const body = rest[0 .. std.mem.indexOf(u8, rest, "\n    }\n") orelse rest.len];
                if (std.mem.indexOf(u8, body, "try entry.bindSession(") != null and std.mem.indexOf(u8, body, "return entry;") != null) continue;
                try std.testing.expect(std.mem.indexOf(u8, body, "entry.finish") != null or std.mem.indexOf(u8, body, ".leave" ++ "(") != null);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 5), locks);
    try std.testing.expectEqual(@as(usize, 19), inbox_locks);
    try std.testing.expectEqual(@as(usize, 1), fence_stores);
    try std.testing.expectEqual(@as(usize, 1), fence_loads);
    try std.testing.expect(entered > 0);
}
