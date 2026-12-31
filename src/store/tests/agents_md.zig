const std = @import("std");
const protocol = @import("../../protocol.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const store_testing = @import("../testing.zig");
const shared_fixtures = @import("../tests.zig");

test "pending historical guidance and bound skills project in order after reopen" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const root = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>";
            const sub = "# AGENTS.md instructions for /repo/sub\n\n<INSTRUCTIONS>\nsub\n</INSTRUCTIONS>";
            const deeper = "# AGENTS.md instructions for /repo/sub/deeper\n\n<INSTRUCTIONS>\ndeeper\n</INSTRUCTIONS>";
            const session = before_reopen: {
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const target = try store_testing.configureTestSession(&storage, "agents-config");
                try store_testing.seedCatalog(&storage, target.slice(), "{\"entries\":[{\"name\":\"demo\",\"description\":\"Demo\",\"path\":\"/gone/demo/SKILL.md\"}]}", "Saved catalog instruction");
                try store_testing.submitTestMessageBound(&storage, &tmp, "agents-first", "agents-first", target.slice(), "first /demo", .{
                    .skills = &.{.{ .name = "demo", .bytes = "demo body" }},
                    .agents_md = &.{ .{ .directory = "/repo", .text = root }, .{ .directory = "/repo/sub", .text = sub } },
                });
                try store_testing.captureAgentsMd(&storage, target.slice(), "/repo/sub/deeper", deeper);
                break :before_reopen target;
            };
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try store_testing.submitTestMessage(&storage, &tmp, "agents-second", "agents-second", session.slice(), "second /demo");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var buffer: [2048]u8 = undefined;
            const request = try shared_fixtures.renderTestingRequest(&storage, binding, &buffer);
            try std.testing.expect(std.mem.endsWith(u8, request, ";Saved catalog instruction;" ++ root ++ ";" ++ sub ++ ";" ++ deeper ++ ";first /demo;demo body;second /demo"));
            try std.testing.expectEqual(1, std.mem.count(u8, request, "demo body"));
            const Entry = struct { kind: u64, bytes: []const u8 };
            const expected = [_]Entry{
                .{ .kind = 5, .bytes = root },
                .{ .kind = 5, .bytes = sub },
                .{ .kind = 5, .bytes = deeper },
                .{ .kind = 1, .bytes = "first /demo" },
                .{ .kind = 4, .bytes = "demo body" },
                .{ .kind = 1, .bytes = "second /demo" },
            };
            const first = try store_testing.queryU64(&storage, "SELECT min(session_position) FROM conversation_entry WHERE session_ref=?1 AND entry_kind IN (1,4,5)", .{session.slice()});
            for (expected, 0..) |entry, offset| {
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e JOIN content c ON c.content_id=e.content_id " ++
                    "WHERE e.session_ref=?1 AND e.session_position=?2 AND e.entry_kind=?3 AND c.digest=?4", .{ session.slice(), first + offset, entry.kind, store_testing.Blob{ .bytes = &protocol.contentDigest(entry.bytes) } }));
            }
        }
    }.run);
}

test "agents md a capture made after a request starts waits for the next request" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try store_testing.configureTestSession(&storage, "agents-later-config");
            const root = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>";
            try store_testing.submitTestMessage(&storage, &tmp, "agents-later-first", "agents-later-first", session.slice(), "first");
            _ = (try storage.admitNextModelAttempt(.{})).?;
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND entry_kind=5", .{session.slice()}));
            try store_testing.captureAgentsMd(&storage, session.slice(), "/repo", root);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture c LEFT JOIN conversation_entry e ON e.session_ref=c.session_ref AND e.source_capture_sequence=c.sequence WHERE c.session_ref=?1 AND e.entry_ordinal IS NULL", .{session.slice()}));
        }
    }.run);
}

test "historical requests omit deleted guidance and skill content and reject private bytes without fencing" {
    try store_testing.forEachEngine(struct {
        const Target = enum { agents_md, skill };
        const Damage = enum { deleted, private };
        const root = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>";
        const skill = "demo body";

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Target)) |target| for (std.enums.values(Damage)) |damage| {
                errdefer std.debug.print("{s} {s}\n", .{ @tagName(damage), @tagName(target) });
                try damaged(case, target, damage);
            };
        }

        fn text(target: Target) []const u8 {
            return switch (target) {
                .agents_md => root,
                .skill => skill,
            };
        }

        fn damaged(case: *store_testing.Case, target: Target, damage: Damage) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const session = try store_testing.configureTestSession(&storage, "agents-gone-config");
            try store_testing.submitTestMessageBound(&storage, &tmp, "agents-gone-first", "agents-gone-first", session.slice(), "first /demo", .{
                .skills = &.{.{ .name = "demo", .bytes = skill }},
                .agents_md = &.{.{ .directory = "/repo", .text = root }},
            });
            const content_id = switch (target) {
                .agents_md => try store_testing.queryU64(&storage, "SELECT content_id FROM context_capture WHERE session_ref=?1 AND kind='agents_md'", .{session.slice()}),
                .skill => try store_testing.queryU64(&storage, "SELECT content_id FROM context_capture WHERE kind='skill'", .{}),
            };
            var before_buffer: [1024]u8 = undefined;
            const projected = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const before = try shared_fixtures.renderTestingRequest(&storage, projected, &before_buffer);
            try std.testing.expect(std.mem.indexOf(u8, before, text(target)) != null);
            switch (damage) {
                .deleted => try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id}),
                .private => try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{content_id}),
            }
            var rendered: [1024]u8 = undefined;
            const request = shared_fixtures.renderTestingRequest(&storage, projected, &rendered);
            switch (damage) {
                .private => try std.testing.expectError(error.SessionDamaged, request),
                .deleted => try std.testing.expectEqualStrings(try std.mem.replaceOwned(u8, arena.allocator(), before, text(target), ""), try request),
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a content row a database team deleted keeps its identity when the Store reloads its identities, so its capture never shows another text" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const session = try store_testing.configureTestSession(&storage, "agents-reissue-config");
            const root = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>";
            const later = "a later Message's text";
            try store_testing.submitTestMessageBound(&storage, &tmp, "agents-reissue-first", "agents-reissue-first", session.slice(), "first", .{ .agents_md = &.{.{ .directory = "/repo", .text = root }} });
            const content_id = try store_testing.queryU64(&storage, "SELECT content_id FROM context_capture WHERE session_ref=?1 AND kind='agents_md'", .{session.slice()});
            try std.testing.expectEqual(content_id, try store_testing.queryU64(&storage, "SELECT max(content_id) FROM content", .{}));
            var before_buffer: [1024]u8 = undefined;
            const projected = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const before = try shared_fixtures.renderTestingRequest(&storage, projected, &before_buffer);
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});

            try store_testing.reloadIdentities(&storage);
            try store_testing.submitTestMessage(&storage, &tmp, "agents-reissue-later", "agents-reissue-later", session.slice(), later);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id=?1", .{content_id}));

            var rendered: [1024]u8 = undefined;
            try std.testing.expectEqualStrings(try std.mem.replaceOwned(u8, arena.allocator(), before, root, ""), try shared_fixtures.renderTestingRequest(&storage, projected, &rendered));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "stored captures survive a compaction floor only for guidance and the first Message's skills" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "floor-config", "bypass");
            const guidance = "# AGENTS.md instructions for /removed\n\n<INSTRUCTIONS>\nsaved\n</INSTRUCTIONS>";
            try store_testing.submitTestMessageBound(&storage, &tmp, "floor-first", "floor-first", session.slice(), "first /demo", .{
                .skills = &.{.{ .name = "demo", .bytes = "first skill" }},
                .agents_md = &.{.{ .directory = "/removed", .text = guidance }},
            });
            _ = try shared_fixtures.proposeBash(&storage, &tmp, session.slice(), "{\"operation\":\"open\",\"directory\":\"/repo\"}");
            const action = (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
            _ = try storage.settleActionAttemptResult(action, .succeeded, .{ .value = .{ .text = guidance } }, .{});
            try store_testing.submitTestMessageBound(&storage, &tmp, "floor-last", "floor-last", session.slice(), "later /demo", .{
                .skills = &.{.{ .name = "demo", .bytes = "later skill" }},
            });
            const full = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var buffer: [4096]u8 = undefined;
            const before = try shared_fixtures.renderTestingRequest(&storage, full, &buffer);
            try std.testing.expectEqual(2, std.mem.count(u8, before, guidance));
            try std.testing.expect(std.mem.endsWith(u8, before, ";later /demo;later skill"));
            try storage.settleModelAttemptFailure(full, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            const compact = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.setHistoryFloorForTesting(&storage, compact.operation_id, "later skill", 1);
            const after = try shared_fixtures.renderTestingRequest(&storage, compact, &buffer);
            try std.testing.expect(std.mem.endsWith(u8, after, ";" ++ guidance ++ ";first /demo;first skill"));
            try std.testing.expectEqual(1, std.mem.count(u8, after, guidance));
        }
    }.run);
}
