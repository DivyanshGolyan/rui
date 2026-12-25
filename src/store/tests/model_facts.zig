const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const store_testing = @import("../testing.zig");
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const runtime_catalog = @import("../../model_catalog.zig");
const RoundMeter = shared_fixtures.RoundMeter;
const TwinRounds = shared_fixtures.TwinRounds;
const openai_facts: runtime_catalog.Selection = .{ .providers = &.{"openai"} };
const origin = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

fn openai(id: []const u8) runtime_catalog.Key {
    return .{ .provider = "openai", .id = id };
}

test "other providers cost no catalog result space and wide live keys page within one generation" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const provider: *const [runtime_catalog.max_provider_bytes]u8 = &@splat('p');
            const count = @import("../../model_list.zig").max_live_models;
            const keys = try a.alloc(runtime_catalog.Key, count);
            const entries = try a.alloc(runtime_catalog.Entry, count + 1);
            for (keys, 0..) |*key, i| {
                const id = try std.fmt.allocPrint(a, "{d:0>32}", .{i});
                key.* = .{ .provider = provider, .id = id };
                entries[i + 1] = .{ .provider = provider, .id = id, .context_window = @intCast(i + 10), .efforts = .{} };
            }
            entries[0] = .{ .provider = "a", .id = keys[0].id, .context_window = 3, .output_limit = 1, .efforts = .init(.{ .high = true }) };
            var bytes: [4096]u8 = undefined;
            var room: std.heap.FixedBufferAllocator = .init(&bytes);
            var baseline: ?usize = null;
            for ([_]usize{ 1, entries.len }) |n| {
                try storage.saveModelFacts(entries[0..n], null, null);
                room.reset();
                const read = TwinRounds.start(&storage);
                const selected = try storage.readModelCatalog(room.allocator(), .{ .providers = &.{"a"} });
                try std.testing.expectEqual(1, read.taken());
                try std.testing.expectEqualDeep(@as([]const runtime_catalog.Entry, entries[0..1]), selected);
                if (baseline) |used| try std.testing.expectEqual(used, room.end_index);
                baseline = room.end_index;
            }
            const picked = try storage.readModelCatalog(a, .{ .providers = &.{"a"}, .keys = keys });
            try std.testing.expectEqualDeep(@as([]const runtime_catalog.Entry, entries), picked);
        }
    }.run);
}

test "model fact refresh reads existence once before batched writes" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const count = 4100;
            const allocator = std.testing.allocator;
            const ids = try allocator.alloc([32]u8, count);
            defer allocator.free(ids);
            const entries = try allocator.alloc(@import("../../model_catalog.zig").Entry, count);
            defer allocator.free(entries);
            for (0..3) |refresh| {
                const offset: usize = if (refresh == 0) 0 else count / 2;
                for (entries, ids, 0..) |*entry, *id, index| entry.* = .{
                    .id = try std.fmt.bufPrint(id, "catalog-{d}", .{count - index + offset}),
                    .context_window = @intCast(100 + refresh),
                    .efforts = .{},
                    .provider = "openai",
                };
                const rounds = TwinRounds.start(&storage);
                const before = RoundMeter.QueryShape.snapshot(&storage);
                try storage.saveModelFacts(entries, "\"batch\"", null);
                const shape = RoundMeter.QueryShape.snapshot(&storage).since(before);
                std.debug.print("model facts: {d} entries, {d} Access rounds\n", .{ count, rounds.taken() });
                const pages: u16 = if (case.engine == .mysql) count / @import("../pass_plan.zig").capacity(.write) else 0;
                try std.testing.expectEqual(2 + pages, rounds.taken());
                if (case.engine == .mysql) {
                    const fact_and_source_writes = count + 1;
                    const write_passes = (fact_and_source_writes + 11) / 12;
                    const read_passes = 1;
                    const fence_and_commit_passes: u64 = @intFromBool(fact_and_source_writes % 12 == 0);
                    const expected_passes: u64 = read_passes + write_passes + fence_and_commit_passes;
                    try std.testing.expectEqual(expected_passes, shape.access_passes);
                    try std.testing.expectEqual(@as(u64, 0), shape.controls);
                    try std.testing.expectEqual(expected_passes, shape.queries);
                    try std.testing.expectEqual(shape.expected(), shape.queries);
                }
                try std.testing.expectEqual(@as(u64, refresh + 1), (try storage.readModelCatalogSource()).?.generation);
                try std.testing.expectEqual(@as(?u32, @intCast(100 + refresh)), (try storage.modelFact(entries[0].key())).?.context_window);
                try std.testing.expectEqual(@as(u64, count), try store_testing.queryU64(&storage, "SELECT count(*) FROM provider_model_fact fact JOIN store source ON source.catalog_generation=fact.generation WHERE source.slot=1", .{}));
            }
            const keys = [_]runtime_catalog.Key{ entries[count - 1].key(), entries[0].key() };
            var bytes: [4096]u8 = undefined;
            var room: std.heap.FixedBufferAllocator = .init(&bytes);
            const lookup = TwinRounds.start(&storage);
            const picked = try storage.readModelCatalog(room.allocator(), .{ .keys = &keys });
            try std.testing.expectEqual(1, lookup.taken());
            try std.testing.expectEqual(keys.len, picked.len);
            for (keys, picked) |key, entry| try std.testing.expectEqualDeep(key, entry.key());
        }
    }.run);
}

const runtime_catalog_facts: []const runtime_catalog.Entry = &.{
    .{ .id = "gpt-6.1-sol", .context_window = 100, .efforts = .init(.{ .none = true }), .provider = "openai" },
    .{ .id = "runtime-null", .context_window = null, .efforts = .{}, .provider = "openai" },
    .{ .id = "runtime-only", .context_window = 200, .efforts = .init(.{ .high = true }), .provider = "openai" },
    .{ .id = "gpt-6.1-sol", .context_window = 300, .output_limit = 33, .efforts = .initOne(.low), .provider = "wafer.ai" },
    .{ .id = "runtime-private", .context_window = 400, .efforts = .{}, .provider = "wafer.ai" },
};

test "runtime catalog model list selects one owned generation and survives reopen" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var open = true;
            defer if (open) storage.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const need: runtime_catalog.Selection = .{
                .providers = &.{"openai"},
                .keys = &.{
                    .{ .provider = "wafer.ai", .id = "gpt-6.1-sol" },
                    .{ .provider = "wafer.ai", .id = "runtime-only" },
                },
            };
            const rounds = TwinRounds.start(&storage);
            try std.testing.expectEqual(0, (try storage.readModelCatalog(arena.allocator(), .{})).len);
            try std.testing.expectEqual(0, rounds.taken());
            const fallback = try storage.readModelCatalog(arena.allocator(), .{ .keys = &.{openai("gpt-6.1-sol")} });
            try std.testing.expectEqual(1, rounds.taken());
            try std.testing.expectEqual(1, fallback.len);
            try std.testing.expectEqualStrings("openai", fallback[0].provider);
            try std.testing.expectEqualStrings("gpt-6.1-sol", fallback[0].id);
            try std.testing.expect(fallback[0].efforts.contains(.low));
            try storage.saveModelFacts(runtime_catalog_facts, "\"runtime\"", origin);
            const read = TwinRounds.start(&storage);
            const selected = try storage.readModelCatalog(arena.allocator(), need);
            try std.testing.expectEqual(1, read.taken());
            try std.testing.expectEqual(4, selected.len);
            const saved = runtime_catalog.forProvider(selected, "openai");
            try std.testing.expectEqual(3, saved.len);
            try std.testing.expectEqual(@as(?u32, 100), runtime_catalog.find(saved, "gpt-6.1-sol").?.context_window);
            try std.testing.expect(runtime_catalog.find(saved, "gpt-6.1-sol").?.efforts.contains(.none));
            try std.testing.expect(!runtime_catalog.find(saved, "gpt-6.1-sol").?.efforts.contains(.low));
            try std.testing.expectEqual(@as(?u32, null), runtime_catalog.find(saved, "runtime-null").?.context_window);
            try std.testing.expect(runtime_catalog.find(saved, "gpt-6.1-terra") == null);
            try std.testing.expectEqual(@as(?u32, 33), (try storage.modelFact(.{ .provider = "wafer.ai", .id = "gpt-6.1-sol" })).?.output_limit);
            try std.testing.expect(try storage.modelFact(.{ .provider = "Wafer.ai", .id = "gpt-6.1-sol" }) == null);
            try storage.close();
            open = false;
            for (selected, runtime_catalog_facts[0..4]) |actual, wanted| {
                try std.testing.expectEqualStrings(wanted.provider, actual.provider);
                try std.testing.expectEqualStrings(wanted.id, actual.id);
                try std.testing.expectEqual(wanted.context_window, actual.context_window);
                try std.testing.expectEqual(wanted.output_limit, actual.output_limit);
                try std.testing.expectEqual(wanted.efforts, actual.efforts);
            }
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            open = true;
            const reopened = try storage.readModelCatalog(arena.allocator(), need);
            try std.testing.expectEqualDeep(selected, reopened);
            try std.testing.expectEqualStrings(origin, (try storage.readModelCatalogSource()).?.origin.?.slice());
            try storage.saveModelFacts(&.{}, "\"empty\"", null);
            try std.testing.expectEqual(0, (try storage.readModelCatalog(arena.allocator(), need)).len);
            try std.testing.expectEqualStrings("gpt-6.1-sol", selected[0].id);
            try std.testing.expectEqual(@as(?u32, 100), selected[0].context_window);
            try storage.close();
            open = false;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            open = true;
            try std.testing.expectEqual(0, (try storage.readModelCatalog(arena.allocator(), need)).len);
        }
    }.run);
}

fn runtimeCatalogCreation(storage: *Store, key: []const u8, model: []const u8, effort: ?[]const u8, trigger: []const u8, rejection: ?protocol.ConfigurationRejection) !void {
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var command = try completeConfiguration(key, "", try canonicalCwd(std.testing.io, &workspace_buffer), model);
    try command.configuration.compaction_trigger.value.set(trigger);
    command.configuration.reasoning_effort.state = if (effort != null) .value else .explicit_null;
    if (effort) |value| try command.configuration.reasoning_effort.value.set(value);
    const reply = try storage.configure(&command, .{});
    if (rejection) |expected| {
        try std.testing.expect(reply == .rejected);
        try std.testing.expectEqual(expected, reply.rejected.code);
    } else {
        try std.testing.expect(reply == .accepted);
        const current = (try store_core.readSessionForTesting(storage, reply.accepted.session.slice())).?;
        try std.testing.expectEqualStrings(model, current.model.slice());
        try std.testing.expectEqual(try std.fmt.parseInt(u64, trigger, 10), current.compaction_trigger.?);
    }
}

test "runtime catalog configuration admission accepts and refuses selected saved facts" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try runtimeCatalogCreation(&storage, "runtime-fallback-yes", "gpt-6.1-sol", "low", "1000", null);
            try runtimeCatalogCreation(&storage, "runtime-fallback-no", "gpt-6.1-sol", "none", "1000", .unsupported_reasoning_effort);
            try storage.saveModelFacts(runtime_catalog_facts, null, null);
            try runtimeCatalogCreation(&storage, "runtime-changed-yes", "gpt-6.1-sol", "none", "100", null);
            try runtimeCatalogCreation(&storage, "runtime-changed-window", "gpt-6.1-sol", "none", "101", .compact_at_too_large);
            try runtimeCatalogCreation(&storage, "runtime-changed-effort", "gpt-6.1-sol", "low", "100", .unsupported_reasoning_effort);
            try runtimeCatalogCreation(&storage, "runtime-only-yes", "runtime-only", "high", "200", null);
            try runtimeCatalogCreation(&storage, "runtime-only-window", "runtime-only", "high", "201", .compact_at_too_large);
            try runtimeCatalogCreation(&storage, "runtime-only-effort", "runtime-only", "low", "200", .unsupported_reasoning_effort);
            try runtimeCatalogCreation(&storage, "runtime-null-window", "runtime-null", null, "2000000", null);
            try runtimeCatalogCreation(&storage, "runtime-null-effort", "runtime-null", "low", "2000000", .unsupported_reasoning_effort);
            try runtimeCatalogCreation(&storage, "runtime-removed", "gpt-6.1-terra", "none", "2000000", null);
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("runtime-retained-create", "", try canonicalCwd(std.testing.io, &workspace_buffer), "gpt-6.1-sol");
            try create.configuration.compaction_trigger.value.set("100");
            try create.configuration.reasoning_effort.value.set("none");
            const session = (try storage.configure(&create, .{})).accepted.session;
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try runtimeCatalogCreation(&storage, "runtime-reopen-yes", "gpt-6.1-sol", "none", "100", null);
            try runtimeCatalogCreation(&storage, "runtime-reopen-no", "gpt-6.1-sol", "low", "100", .unsupported_reasoning_effort);
            try storage.saveModelFacts(&.{.{ .id = "gpt-6.1-sol", .context_window = 50, .efforts = .init(.{ .low = true }), .provider = "openai" }}, null, null);
            var update: wire_request.ConfigureCommand = .{ .session = session };
            try update.key.set("runtime-retained-window");
            var reply = try storage.configure(&update, .{});
            try std.testing.expect(reply == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.compact_at_too_large, reply.rejected.code);
            try update.key.set("runtime-retained-effort");
            update.configuration.compaction_trigger.state = .value;
            try update.configuration.compaction_trigger.value.set("50");
            reply = try storage.configure(&update, .{});
            try std.testing.expect(reply == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.unsupported_reasoning_effort, reply.rejected.code);
            try update.key.set("runtime-retained-accept");
            update.configuration.reasoning_effort.state = .value;
            try update.configuration.reasoning_effort.value.set("low");
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            const current = (try store_core.readSessionForTesting(&storage, session.slice())).?;
            try std.testing.expectEqual(@as(?u64, 50), current.compaction_trigger);
            try std.testing.expectEqual(@as(?protocol.ReasoningEffort, .low), current.reasoning_effort);
            try storage.saveModelFacts(&.{.{ .id = "gpt-6.1-sol", .context_window = null, .efforts = .init(.{ .none = true }), .provider = "openai" }}, null, null);
            try runtimeCatalogCreation(&storage, "runtime-shipped-null-window", "gpt-6.1-sol", "none", "2000000", null);
            try storage.saveModelFacts(&.{}, null, null);
            try runtimeCatalogCreation(&storage, "runtime-empty", "gpt-6.1-sol", null, "2000000", null);
            try runtimeCatalogCreation(&storage, "runtime-empty-effort", "runtime-only", "low", "2000000", null);
        }
    }.run);
}

test "runtime catalog failed publication retains the selected generation for consumers" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            {
                defer storage.close() catch unreachable;
                try storage.saveModelFacts(&.{.{ .id = "kept", .context_window = 100, .efforts = .{}, .provider = "openai" }}, "\"old\"", origin);
                try std.testing.expectError(error.ColumnRuleRefused, storage.saveModelFacts(&.{
                    .{ .id = "kept", .context_window = 200, .efforts = .init(.{ .low = true }), .provider = "openai" },
                    .{ .id = "", .context_window = null, .efforts = .{}, .provider = "openai" },
                }, "\"new\"", null));
                try std.testing.expect(storage.isFenced());
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                try std.testing.expectError(error.MultiLaneDispatchUnavailable, storage.readModelCatalog(arena.allocator(), openai_facts));
            }
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const source = (try storage.readModelCatalogSource()).?;
            try std.testing.expectEqual(@as(u64, 1), source.generation);
            try std.testing.expectEqualStrings("\"old\"", source.etag.?.slice());
            try std.testing.expectEqualStrings(origin, source.origin.?.slice());
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const rounds = TwinRounds.start(&storage);
            const facts = try storage.readModelCatalog(arena.allocator(), openai_facts);
            try std.testing.expect(rounds.taken() <= 1);
            try std.testing.expectEqual(1, facts.len);
            try std.testing.expectEqualStrings("kept", facts[0].id);
            try std.testing.expectEqual(@as(?u32, 100), facts[0].context_window);
            try runtimeCatalogCreation(&storage, "runtime-rollback-accept", "kept", null, "100", null);
            try runtimeCatalogCreation(&storage, "runtime-rollback-refuse", "kept", null, "101", .compact_at_too_large);
            try runtimeCatalogCreation(&storage, "runtime-rollback-effort", "kept", "low", "100", .unsupported_reasoning_effort);
        }
    }.run);
}

test "saved model facts replace generations and hide removed ids" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const allocator = std.testing.allocator;
            var arena: std.heap.ArenaAllocator = .init(allocator);
            defer arena.deinit();
            const first = try @import("../../models_dev.zig").parse(arena.allocator(),
                \\{"openai":{"models":{"a":{"limit":{"context":100},"reasoning_options":[{"type":"effort","values":["low","high"]}]},"b":{}}},"other":{"models":{"c":{}}}}
            );
            try std.testing.expect(try storage.readModelCatalogSource() == null);
            try std.testing.expectError(error.InvalidCatalogOrigin, storage.saveModelFacts(first, null, "short"));
            try std.testing.expect(!storage.isFenced());
            try storage.saveModelFacts(first, "\"one\"", origin);
            const source = (try storage.readModelCatalogSource()).?;
            try std.testing.expectEqual(@as(u64, 1), source.generation);
            try std.testing.expectEqualStrings("\"one\"", source.etag.?.slice());
            try std.testing.expect(source.fetched_at > 0);
            const a = (try storage.modelFact(openai("a"))).?;
            try std.testing.expectEqual(@as(?u32, 100), a.context_window);
            try std.testing.expectEqual(@as(u8, @intCast(first[0].efforts.bits.mask)), a.efforts);
            try std.testing.expectEqualStrings(origin, source.origin.?.slice());
            try std.testing.expect(source.scope == null);
            const ids = try storage.readModelCatalog(arena.allocator(), openai_facts);
            try std.testing.expectEqual(@as(usize, 2), ids.len);
            try std.testing.expectEqualStrings("a", ids[0].id);
            try std.testing.expectEqualStrings("b", ids[1].id);
            const second = try @import("../../models_dev.zig").parse(arena.allocator(),
                \\{"openai":{"models":{"b":{"limit":{"context":200}}}}}
            );
            try storage.saveModelFacts(second, null, null);
            try std.testing.expectEqual(@as(u64, 2), (try storage.readModelCatalogSource()).?.generation);
            try std.testing.expect(try storage.modelFact(openai("a")) == null);
            try std.testing.expect(try storage.modelFact(.{ .provider = "other", .id = "c" }) == null);
            try std.testing.expectEqual(@as(?u32, 200), (try storage.modelFact(openai("b"))).?.context_window);
            try std.testing.expect((try storage.readModelCatalogSource()).?.etag == null);
            try std.testing.expect((try storage.readModelCatalogSource()).?.origin == null);
            const current_ids = try storage.readModelCatalog(arena.allocator(), openai_facts);
            try std.testing.expectEqual(@as(usize, 1), current_ids.len);
            try std.testing.expectEqualStrings("b", current_ids[0].id);
            try storage.saveModelFacts(first, "\"three\"", null);
            try std.testing.expectEqual(@as(u64, 3), (try storage.readModelCatalogSource()).?.generation);
            try std.testing.expectEqual(@as(?u32, 100), (try storage.modelFact(openai("a"))).?.context_window);
            try std.testing.expect((try storage.modelFact(.{ .provider = "other", .id = "c" })) != null);
            try storage.saveModelFacts(&.{}, null, null);
            try std.testing.expectEqual(@as(u64, 4), (try storage.readModelCatalogSource()).?.generation);
            for (first) |entry| try std.testing.expect(try storage.modelFact(entry.key()) == null);
        }
    }.run);
}

test "model facts publish once across the queue boundary and update a repeated ID" {
    const width = comptime @import("../pass_plan.zig").capacity(.write);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try @import("../mysql_testing.zig").openLive(&storage, &tmp);
    defer storage.close() catch unreachable;
    var ids: [width + 1][32]u8 = undefined;
    var entries: [width + 1]@import("../../model_catalog.zig").Entry = undefined;
    for (&entries, &ids, 0..) |*entry, *id, i| entry.* = .{
        .id = try std.fmt.bufPrint(id, "model-{d}", .{i % width}),
        .context_window = @intCast(i + 1),
        .efforts = .{},
        .provider = "openai",
    };
    for ([_]usize{ width - 2, width - 1, width, width + 1 }, 1..) |count, generation| {
        try storage.saveModelFacts(entries[0..count], null, null);
        try std.testing.expectEqual(generation, (try storage.readModelCatalogSource()).?.generation);
        const expected: u32 = if (count > width) width + 1 else 1;
        try std.testing.expectEqual(@as(?u32, expected), (try storage.modelFact(entries[0].key())).?.context_window);
    }
}
