const std = @import("std");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const sqlite = @import("../sqlite.zig");
const tests = @import("../tests.zig");
const store_testing = @import("../testing.zig");

test "an engine OutOfMemory under configure, Session read or tool settlement answers OutOfMemory without fencing" {
    for ([_]enum { configure, read, tool }{ .configure, .read, .tool }) |door| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.testingStore(&.{ .engine = .sqlite }, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        var create = try store_testing.completeConfiguration("engine-oom", "", "model-a");
        if (door == .tool) {
            create.configuration.tools = try .of(&.{ "find_tools", "shell" });
            create.configuration.loaded_tools = try .of(&.{"find_tools"});
        }
        const session = (try storage.configure(&create, .{})).accepted.session;
        const binding = if (door == .tool) binding: {
            try store_testing.submitTestMessage(&storage, &tmp, "engine-oom-input", "engine-oom-message", session.slice(), "find shell");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]tests.TestingCall{.{ .item_id = "find", .name = "find_tools", .encoded_call_id = "find", .decoded_call_id = "find", .encoded_arguments = "{\\\"words\\\":\\\"shell\\\"}", .decoded_arguments = "{\"words\":\"shell\"}" }};
            try tests.settleCallsForTesting(&storage, &tmp, model, "engine-oom-calls", &calls);
            const input = (try storage.nextCoreWork(.fromFree(1, true))).?.action;
            try std.testing.expect(input.tool == .find_tools);
            break :binding input.binding;
        } else undefined;
        const cache = &store_testing.engineOf(storage.testingLane()).sqlite.statements;
        var cached: [512][*:0]const u8 = undefined;
        var count: usize = 0;
        for (cache.slots) |slot| if (slot.sql) |sql| if (std.mem.indexOf(u8, std.mem.span(sql), "temp.") == null) {
            cached[count] = sql;
            count += 1;
        };
        for (cached[0..count]) |sql| cache.remove(sql);
        sqlite.testing_fail_next_insert = true;
        defer sqlite.testing_fail_next_insert = false;
        switch (door) {
            .configure => {
                var update = try store_testing.completeConfiguration("engine-oom-update", session.slice(), "model-a");
                try std.testing.expectError(error.OutOfMemory, storage.configure(&update, .{}));
            },
            .read => try std.testing.expectError(error.OutOfMemory, storage.inspectSessionForTesting(session.slice())),
            .tool => {
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                var words: @import("../../find_tools_words.zig").FindTools = .{ .count = 1 };
                words.words[0] = "shell";
                try std.testing.expectError(error.OutOfMemory, storage.findTools(binding, arena.allocator(), &words, null, .{}));
            },
        }
        try std.testing.expect(!sqlite.testing_fail_next_insert);
        try std.testing.expect(!storage.isFenced());
    }
}
