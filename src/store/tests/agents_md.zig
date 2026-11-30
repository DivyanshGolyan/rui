const std = @import("std");
const protocol = @import("../../protocol.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const store_testing = @import("../testing.zig");
const skills_domain = @import("../domain/skills.zig");

const Message = struct { key: []const u8, text: []const u8, capture: skills_domain.MessageCapture };

fn submit(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, message: Message) !void {
    var command = try store_testing.completeMessage(message.key, session, try tmp.dir.createFile(std.testing.io, message.key, .{ .read = true }), message.text);
    try command.text.file.?.writeStreamingAll(std.testing.io, message.text);
    defer command.removeTemporaryContent(std.testing.io) catch unreachable;
    try std.testing.expect(storage.submitMessageCapturedSkills(&command, null, null, &message.capture, .{}) == .accepted);
}

test "agents md captures save once per directory and show ahead of the next request's Messages" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try store_testing.configureTestSession(&storage, "agents-config");

            var before: Store.AgentsMdState = .{};
            try storage.readAgentsMd(session.slice(), &before);
            try std.testing.expectEqual(@as(usize, 0), before.shown.count);
            try std.testing.expect(before.workspace.len != 0);
            var missing: Store.AgentsMdState = .{};
            try std.testing.expectError(error.SessionNotFound, storage.readAgentsMd("zzzzzz", &missing));

            const root = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>";
            const sub = "# AGENTS.md instructions for /repo/sub\n\n<INSTRUCTIONS>\nsub\n</INSTRUCTIONS>";
            const deeper = "# AGENTS.md instructions for /repo/sub/deeper\n\n<INSTRUCTIONS>\ndeeper\n</INSTRUCTIONS>";
            try submit(&storage, &tmp, session.slice(), .{ .key = "agents-first", .text = "first /demo", .capture = .{ .bound = .{
                .skills = &.{.{ .name = "demo", .bytes = "demo body" }},
                .agents_md = &.{ .{ .directory = "/repo", .text = root }, .{ .directory = "/repo/sub", .text = sub } },
            } } });
            try submit(&storage, &tmp, session.slice(), .{ .key = "agents-second", .text = "second", .capture = .{ .bound = .{
                .agents_md = &.{ .{ .directory = "/repo/sub", .text = sub }, .{ .directory = "/repo/sub/deeper", .text = deeper } },
            } } });
            try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM agents_md_capture WHERE session_ref=?1", .{session.slice()}));

            var after: Store.AgentsMdState = .{};
            try storage.readAgentsMd(session.slice(), &after);
            try std.testing.expectEqual(@as(usize, 3), after.shown.count);
            for ([_][]const u8{ "/repo", "/repo/sub", "/repo/sub/deeper" }) |directory| try std.testing.expect(after.shown.has(directory));
            try std.testing.expect(!after.shown.has("/repo/other"));

            _ = (try storage.admitNextModelAttempt(.{})).?;
            const Entry = struct { kind: u64, bytes: []const u8 };
            const expected = [_]Entry{
                .{ .kind = 5, .bytes = root },
                .{ .kind = 5, .bytes = sub },
                .{ .kind = 5, .bytes = deeper },
                .{ .kind = 1, .bytes = "first /demo" },
                .{ .kind = 4, .bytes = "demo body" },
                .{ .kind = 1, .bytes = "second" },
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
            try submit(&storage, &tmp, session.slice(), .{ .key = "agents-later-first", .text = "first", .capture = .{ .bound = .{} } });
            _ = (try storage.admitNextModelAttempt(.{})).?;
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND entry_kind=5", .{session.slice()}));
            try submit(&storage, &tmp, session.slice(), .{ .key = "agents-later-second", .text = "second", .capture = .{ .bound = .{ .agents_md = &.{.{ .directory = "/repo", .text = root }} } } });
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM agents_md_capture c LEFT JOIN conversation_entry e ON e.session_ref=c.session_ref AND e.source_capture_sequence=c.sequence WHERE c.session_ref=?1 AND e.entry_ordinal IS NULL", .{session.slice()}));
        }
    }.run);
}
