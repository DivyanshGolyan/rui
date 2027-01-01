const std = @import("std");
const protocol = @import("../../protocol.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const store_testing = @import("../testing.zig");
const skills_domain = @import("../domain/skills.zig");
const command_domain = @import("../domain/command.zig");
const shared_fixtures = @import("../tests.zig");
const agents_md_domain = @import("../domain/agents_md.zig");
const wire_request = @import("../../wire_request.zig");

const Message = struct { key: []const u8, text: []const u8, capture: skills_domain.MessageCapture };

fn submit(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, message: Message) !void {
    try std.testing.expect(try offer(storage, tmp, session, message, .{}) == .accepted);
}

fn offer(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, message: Message, faults: store_core.Faults) !command_domain.MessageReply {
    var command = try store_testing.completeMessage(message.key, session, try tmp.dir.createFile(std.testing.io, message.key, .{ .read = true }), message.text);
    try command.text.file.?.writeStreamingAll(std.testing.io, message.text);
    defer command.removeTemporaryContent(std.testing.io) catch unreachable;
    return storage.submitMessageCapturedSkills(&command, null, null, &message.capture, faults);
}

const Captured = struct {
    digests: [4][32]u8 = undefined,
    found: [4]agents_md_domain.captured.Result = undefined,
    query: Store.AgentsMdQuery = .{},

    fn read(captured: *Captured, storage: *Store, session: []const u8, directories: []const []const u8) !void {
        for (directories, captured.digests[0..directories.len]) |directory, *digest| digest.* = agents_md_domain.directoryDigest(directory);
        captured.query = .{ .directories = captured.digests[0..directories.len], .captured = captured.found[0..directories.len] };
        try storage.readAgentsMd(session, &captured.query);
    }

    fn flags(captured: *const Captured, comptime count: usize) [count]bool {
        var out: [count]bool = undefined;
        for (&out, 0..) |*flag, index| flag.* = captured.query.isCaptured(index);
        return out;
    }
};

fn captures(storage: *Store, session: []const u8) !u64 {
    return store_testing.queryU64(storage, "SELECT count(*) FROM context_capture WHERE session_ref=?1 AND kind='agents_md'", .{session});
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

            const asked = [_][]const u8{ "/repo", "/repo/sub", "/repo/sub/deeper", "/repo/other" };
            var before: Captured = .{};
            try before.read(&storage, session.slice(), &asked);
            try std.testing.expectEqual([_]bool{ false, false, false, false }, before.flags(asked.len));
            try std.testing.expect(before.query.workspace.len != 0);
            var missing: Captured = .{};
            try std.testing.expectError(error.SessionNotFound, missing.read(&storage, "zzzzzz", &asked));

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
            try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture WHERE session_ref=?1 AND kind='agents_md'", .{session.slice()}));

            var after: Captured = .{};
            try after.read(&storage, session.slice(), &asked);
            try std.testing.expectEqual([_]bool{ true, true, true, false }, after.flags(asked.len));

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
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture c LEFT JOIN conversation_entry e ON e.session_ref=c.session_ref AND e.source_capture_sequence=c.sequence WHERE c.session_ref=?1 AND e.entry_ordinal IS NULL", .{session.slice()}));
        }
    }.run);
}

test "agents md files read beside a skill that failed are saved only where the Message cannot be refused" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try store_testing.configureTestSession(&storage, "agents-failed-parent");
            const root = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>";
            const failed: skills_domain.MessageCapture = .{ .failed = .{
                .skill = .{ .code = .skill_file_unavailable, .bytes = "Rui could not read skill demo: FileNotFound." },
                .bound = .{ .agents_md = &.{.{ .directory = "/repo", .text = root }} },
            } };

            try std.testing.expect(try offer(&storage, &tmp, parent.slice(), .{ .key = "agents-failed-message", .text = "use /demo", .capture = failed }, .{}) != .accepted);
            try std.testing.expectEqual(@as(u64, 0), try captures(&storage, parent.slice()));

            const child = try store_testing.configureTestSession(&storage, "agents-failed-child");
            try store_testing.attach(&storage, parent.slice(), child.slice());
            try store_testing.submitTestMessage(&storage, &tmp, "agents-failed-task", "agents-failed-task", child.slice(), "answer");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.settleItemsForTesting(&storage, &tmp, model, &.{"{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"use /demo\"}]}"}, "use /demo");
            try std.testing.expect(try store_testing.deliverChildEndingBound(&storage, model.turn_id, &failed, .{}));
            try std.testing.expectEqual(@as(u64, 1), try captures(&storage, parent.slice()));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture s JOIN admission m ON m.admission_id=s.admission_id WHERE m.session_ref=?1", .{parent.slice()}));
        }
    }.run);
}

const BashCall = struct { session: []const u8, model: @import("../../attempt.zig").AttemptBinding, action: @import("../../attempt.zig").ActionAttemptBinding };

fn runningBash(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8) !BashCall {
    const session = try shared_fixtures.configureTestSessionWithMode(storage, key, "bypass");
    try store_testing.submitTestMessage(storage, tmp, "agents-bash-message", "agents-bash-message", session.slice(), "look around");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try shared_fixtures.settleCallsForTesting(storage, tmp, model, "agents-bash-metadata", &.{.{
        .item_id = "agents-bash-item",
        .name = "bash",
        .encoded_call_id = "agents-bash-call",
        .decoded_call_id = "agents-bash-call",
        .encoded_arguments = "{\\\"description\\\":\\\"List\\\",\\\"cmd\\\":\\\"ls sub\\\",\\\"timeout_ms\\\":null}",
        .decoded_arguments = "{\"description\":\"List\",\"cmd\":\"ls sub\",\"timeout_ms\":null}",
    }});
    const action = (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
    var owned: BashCall = .{ .session = undefined, .model = model, .action = action };
    owned.session = try std.testing.allocator.dupe(u8, session.slice());
    return owned;
}

test "agents md files a Bash call reached commit with its result, once per directory, after it in the continuation" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const call = try runningBash(&storage, &tmp, "agents-bash-config");
            defer std.testing.allocator.free(call.session);
            const root = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>";
            const sub = "# AGENTS.md instructions for /repo/sub\n\n<INSTRUCTIONS>\nsub\n</INSTRUCTIONS>";
            try submit(&storage, &tmp, call.session, .{ .key = "agents-bash-meanwhile", .text = "meanwhile", .capture = .{ .bound = .{ .agents_md = &.{.{ .directory = "/repo", .text = root }} } } });
            const reached = [_]@import("../domain/agents_md.zig").Candidate{ .{ .directory = "/repo", .text = root }, .{ .directory = "/repo/sub", .text = sub }, .{ .directory = "/repo/sub", .text = sub } };
            _ = try storage.settleActionAttemptResult(call.action, .succeeded, .{ .value = .{ .text = "x.zig" }, .agents_md = &reached }, .{});
            try std.testing.expectEqual(@as(u64, 2), try captures(&storage, call.session));
            try std.testing.expectError(error.StaleActionAttemptBinding, storage.settleActionAttemptResult(call.action, .failed, .{ .value = .{ .text = "late" }, .agents_md = &.{.{ .directory = "/repo/late", .text = sub }} }, .{}));
            try std.testing.expectEqual(@as(u64, 2), try captures(&storage, call.session));

            _ = (try storage.admitNextModelAttempt(.{})).?;
            const result_position = try store_testing.queryU64(&storage, "SELECT acceptance_position FROM action_operation WHERE action_id=?1", .{call.action.action_id});
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e JOIN content c ON c.content_id=e.content_id " ++
                "WHERE e.session_ref=?1 AND e.entry_kind=5 AND e.session_position>?2 AND c.digest=?3", .{ call.session, result_position, store_testing.Blob{ .bytes = &protocol.contentDigest(sub) } }));
        }
    }.run);
}

test "agents md files a Bash call reached roll back with its result" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const call = try runningBash(&storage, &tmp, "agents-bash-rollback-config");
            defer std.testing.allocator.free(call.session);
            const reached = [_]@import("../domain/agents_md.zig").Candidate{.{ .directory = "/repo", .text = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>" }};
            try std.testing.expectError(error.InjectedCommitFailure, storage.settleActionAttemptResult(call.action, .succeeded, .{ .value = .{ .text = "x.zig" }, .agents_md = &reached }, .{ .before_commit = true }));
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expectEqual(@as(u64, 0), try captures(&storage, call.session));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NOT NULL", .{call.action.action_id}));
        }
    }.run);
}

test "agents md the Store answers for every captured directory, however many the Session holds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try store_testing.configureTestSession(&storage, "agents-many-config");
            var directories: [70][8]u8 = undefined;
            var candidates: [70]agents_md_domain.Candidate = undefined;
            for (&directories, &candidates, 0..) |*directory, *candidate, index| {
                directory.* = "/dir-000".*;
                _ = std.fmt.bufPrint(directory[5..], "{d:0>3}", .{index}) catch unreachable;
                candidate.* = .{ .directory = directory, .text = directory };
            }
            try submit(&storage, &tmp, session.slice(), .{ .key = "agents-many", .text = "many", .capture = .{ .bound = .{ .agents_md = &candidates } } });
            try std.testing.expectEqual(@as(u64, 70), try captures(&storage, session.slice()));
            var answer: Captured = .{};
            try answer.read(&storage, session.slice(), &.{ &directories[0], &directories[63], &directories[64], &directories[69] });
            try std.testing.expectEqual([_]bool{ true, true, true, true }, answer.flags(4));
            try answer.read(&storage, session.slice(), &.{ &directories[69], "/dir-070", &directories[0], "/dir-071" });
            try std.testing.expectEqual([_]bool{ true, false, true, false }, answer.flags(4));
        }
    }.run);
}

test "agents md a reload appends a replacement for each changed file, nothing for an unchanged one, from either reload door" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var path: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try store_testing.completeConfiguration("agents-reload-config", "", try store_testing.canonicalCwd(std.testing.io, &path), "model-a");
            create.configuration.tools = try .of(&.{"skill"});
            const session = (try storage.configure(&create, .{})).accepted.session;
            const root = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>";
            const sub = "# AGENTS.md instructions for /repo/sub\n\n<INSTRUCTIONS>\nsub\n</INSTRUCTIONS>";
            const sub_edited = "# AGENTS.md instructions for /repo/sub\n\n<INSTRUCTIONS>\nsub, edited\n</INSTRUCTIONS>";
            const root_removed = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\n/repo/AGENTS.md was removed. Its earlier instructions for /repo no longer apply.\n</INSTRUCTIONS>";
            try submit(&storage, &tmp, session.slice(), .{ .key = "agents-reload-first", .text = "first", .capture = .{ .bound = .{
                .agents_md = &.{ .{ .directory = "/repo", .text = root }, .{ .directory = "/repo/sub", .text = sub } },
            } } });

            var reload: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
            try reload.key.set("agents-reload-configure");
            const edited: skills_domain.Capture = .{ .reload = .{ .catalog = .{ .entries = &.{} }, .agents_md = &.{ .{ .directory = "/repo", .text = root }, .{ .directory = "/repo/sub", .text = sub_edited } } } };
            try std.testing.expect(try storage.configureWithCapturedSkills(&reload, null, null, &edited, std.testing.allocator, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 3), try captures(&storage, session.slice()));
            try reload.key.set("agents-reload-again");
            try std.testing.expect(try storage.configureWithCapturedSkills(&reload, null, null, &edited, std.testing.allocator, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 3), try captures(&storage, session.slice()));

            try store_testing.submitTestMessage(&storage, &tmp, "agents-reload-input", "agents-reload-message", session.slice(), "reload");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try shared_fixtures.settleCallsForTesting(&storage, &tmp, model, "agents-reload-calls", &.{.{ .item_id = "agents-reload-item", .name = "skill", .encoded_call_id = "agents-reload-call", .decoded_call_id = "agents-reload-call", .encoded_arguments = "{\\\"operation\\\":\\\"reload\\\"}", .decoded_arguments = "{\"operation\":\"reload\"}" }});
            const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            const removed: skills_domain.Capture = .{ .reload = .{ .catalog = .{ .entries = &.{} }, .agents_md = &.{.{ .directory = "/repo", .text = root_removed }} } };
            try storage.settleSkillTool(input.binding, arena.allocator(), &removed, .{});
            try std.testing.expectEqual(@as(u64, 4), try captures(&storage, session.slice()));

            const latest = try storage.readAgentsMdLatest(arena.allocator(), session.slice());
            try std.testing.expectEqual(@as(usize, 2), latest.len);
            try std.testing.expectEqualStrings("/repo/sub", latest[0].directory);
            try std.testing.expect(latest[0].holds(sub_edited) and !latest[0].holds(sub));
            try std.testing.expectEqualStrings("/repo", latest[1].directory);
            try std.testing.expect(latest[1].holds(root_removed) and !latest[1].holds(root));
            try std.testing.expectError(error.SessionNotFound, storage.readAgentsMdLatest(arena.allocator(), "zzzzzz"));

            _ = (try storage.admitNextModelAttempt(.{})).?;
            for ([_][]const u8{ root, sub, sub_edited, root_removed }) |text| {
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry e JOIN content c ON c.content_id=e.content_id WHERE e.session_ref=?1 AND e.entry_kind=5 AND c.digest=?2", .{ session.slice(), store_testing.Blob{ .bytes = &protocol.contentDigest(text) } }));
            }
        }
    }.run);
}

test "an AGENTS.md file or bound skill a database team deleted reaches the model as its stand-in and an AGENTS.md file is captured again, and a private one answers SessionDamaged to every request without fencing" {
    try store_testing.forEachEngine(struct {
        const Target = enum { agents_md, skill };
        const Damage = enum { deleted, private };
        const Reader = enum { projected, latest, door, reload };
        const root = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>";
        const skill = "demo body";

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Target)) |target| for (std.enums.values(Damage)) |damage| for (std.enums.values(Reader)) |reader| {
                if (target == .skill and (reader == .latest or reader == .door or reader == .reload)) continue;
                damaged(case, target, damage, reader) catch |err| {
                    std.debug.print("{s} {s} read by {s}\n", .{ @tagName(damage), @tagName(target), @tagName(reader) });
                    return err;
                };
            };
        }

        fn text(target: Target) []const u8 {
            return switch (target) {
                .agents_md => root,
                .skill => skill,
            };
        }

        fn damaged(case: *store_testing.Case, target: Target, damage: Damage, reader: Reader) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var path: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try store_testing.completeConfiguration("agents-gone-config", "", try store_testing.canonicalCwd(std.testing.io, &path), "model-a");
            create.configuration.tools = try .of(&.{"skill"});
            const session = (try storage.configure(&create, .{})).accepted.session;
            try submit(&storage, &tmp, session.slice(), .{ .key = "agents-gone-first", .text = "first /demo", .capture = .{ .bound = .{
                .skills = &.{.{ .name = "demo", .bytes = skill }},
                .agents_md = &.{.{ .directory = "/repo", .text = root }},
            } } });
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
            switch (reader) {
                .projected => {
                    const request = shared_fixtures.renderTestingRequest(&storage, projected, &rendered);
                    if (damage == .private) {
                        try std.testing.expectError(error.SessionDamaged, request);
                        try std.testing.expect(!storage.isFenced());
                        return;
                    }
                    try std.testing.expectEqualStrings(try std.mem.replaceOwned(u8, arena.allocator(), before, text(target), ""), try request);
                },
                .latest => {
                    const latest = storage.readAgentsMdLatest(arena.allocator(), session.slice());
                    if (damage == .private) return std.testing.expectError(error.SessionDamaged, latest);
                    const found = try latest;
                    try std.testing.expectEqual(@as(usize, 1), found.len);
                    try std.testing.expect(found[0].text == .unavailable and !found[0].holds(root));
                },
                .door, .reload => {
                    const again: []const agents_md_domain.Candidate = &.{.{ .directory = "/repo", .text = root }};
                    if (reader == .door) {
                        const reply = try offer(&storage, &tmp, session.slice(), .{ .key = "agents-gone-again", .text = "again", .capture = .{ .bound = .{ .agents_md = again } } }, .{});
                        if (damage == .private) return std.testing.expect(reply == .session_damaged and !storage.isFenced());
                        try std.testing.expect(reply == .accepted);
                    } else {
                        var reload: wire_request.ConfigureCommand = .{ .session = session, .reload_skills = true };
                        try reload.key.set("agents-gone-reload");
                        const capture: skills_domain.Capture = .{ .reload = .{ .catalog = .{ .entries = &.{} }, .agents_md = again } };
                        const reply = try storage.configureWithCapturedSkills(&reload, null, null, &capture, std.testing.allocator, .{});
                        if (damage == .private) return std.testing.expect(reply == .session_damaged and !storage.isFenced());
                        try std.testing.expect(reply == .accepted);
                    }
                    try std.testing.expectEqual(@as(u64, 2), try captures(&storage, session.slice()));
                    try std.testing.expect((try storage.readAgentsMdLatest(arena.allocator(), session.slice()))[0].holds(root));
                },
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
            try submit(&storage, &tmp, session.slice(), .{ .key = "agents-reissue-first", .text = "first", .capture = .{ .bound = .{ .agents_md = &.{.{ .directory = "/repo", .text = root }} } } });
            const content_id = try store_testing.queryU64(&storage, "SELECT content_id FROM context_capture WHERE session_ref=?1 AND kind='agents_md'", .{session.slice()});
            try std.testing.expectEqual(content_id, try store_testing.queryU64(&storage, "SELECT max(content_id) FROM content", .{}));
            var before_buffer: [1024]u8 = undefined;
            const projected = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const before = try shared_fixtures.renderTestingRequest(&storage, projected, &before_buffer);
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});

            try store_testing.reloadIdentities(&storage);
            try submit(&storage, &tmp, session.slice(), .{ .key = "agents-reissue-later", .text = later, .capture = .{ .bound = .{} } });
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
            try submit(&storage, &tmp, session.slice(), .{ .key = "floor-first", .text = "first /demo", .capture = .{ .bound = .{
                .skills = &.{.{ .name = "demo", .bytes = "first skill" }},
                .agents_md = &.{.{ .directory = "/removed", .text = guidance }},
            } } });
            _ = try shared_fixtures.proposeBash(&storage, &tmp, session.slice(), "{\"cmd\":\"true\",\"description\":\"Read guidance\"}");
            const action = (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
            _ = try storage.settleActionAttemptResult(action, .succeeded, .{ .value = .{ .text = guidance } }, .{});
            try submit(&storage, &tmp, session.slice(), .{ .key = "floor-last", .text = "later /demo", .capture = .{ .bound = .{
                .skills = &.{.{ .name = "demo", .bytes = "later skill" }},
            } } });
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

test "pending historical guidance and bound skills keep their order after reopen and compaction" {
    try store_testing.forEachEngine(struct {
        fn expectHistory(storage: *Store, binding: store_core.AttemptBinding, expected: []const []const u8) !void {
            var view: store_testing.TestingPage = undefined;
            try shared_fixtures.openCheckedView(storage, binding, &view);
            defer view.close();
            while (!try view.validateOutputsStep()) {}
            _ = try view.coverage();
            var cursor: shared_fixtures.TestingHistoryCursor = .{};
            var buffer: [2048]u8 = undefined;
            for (expected) |text| {
                const entry = try cursor.next(&view) orelse return error.TestExpectedEqual;
                try std.testing.expectEqualStrings(text, try shared_fixtures.renderTestingEntry(&view, entry, &buffer));
            }
            try std.testing.expect((try cursor.next(&view)) == null);
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const root = "# AGENTS.md instructions for /gone\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>";
            const sub = "# AGENTS.md instructions for /gone/sub\n\n<INSTRUCTIONS>\nsub\n</INSTRUCTIONS>";
            const session = before_reopen: {
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const create = try store_testing.sessionConfiguration("history-config", "", "model-a");
                const target = (try storage.configure(&create, .{})).accepted.session;
                try store_testing.seedCatalog(&storage, target.slice(), "{\"entries\":[{\"name\":\"demo\",\"description\":\"Demo\",\"path\":\"/gone/demo/SKILL.md\"}]}", "Saved catalog");
                try store_testing.submitTestMessage(&storage, &tmp, "first", "first", target.slice(), "first /demo");
                const admission = try store_testing.queryU64(&storage, "SELECT admission_id FROM admission WHERE session_ref=?1 AND command_key='first'", .{target.slice()});
                try store_testing.seedBound(&storage, target.slice(), admission, .{
                    .skills = &.{.{ .name = "demo", .bytes = "saved skill" }},
                    .agents_md = &.{.{ .directory = "/gone", .text = root }},
                });
                try store_testing.captureAgentsMd(&storage, target.slice(), "/gone/sub", sub);
                break :before_reopen target;
            };
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const detail = @import("../../session_state.zig").detail;
            const saved = try store_testing.queryText(detail.max_bytes, &storage, "SELECT detail FROM session_state WHERE session_ref=?1", .{session.slice()});
            const state = detail.decode(saved.slice()).?;
            try std.testing.expectEqual(2, state.pending.agents_md);
            try std.testing.expectEqual(root.len + sub.len, state.pending.agents_md_bytes);
            try std.testing.expectEqual(1, state.queue.?.skills);
            try std.testing.expectEqual("saved skill".len, state.queue.?.weight.skill_bytes);
            try store_testing.submitTestMessage(&storage, &tmp, "later", "later", session.slice(), "later /demo");
            const full = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const retained = [_][]const u8{ "Saved catalog", root, sub, "first /demo", "saved skill" };
            const complete = retained ++ [_][]const u8{"later /demo"};
            try expectHistory(&storage, full, &complete);
            try storage.settleModelAttemptFailure(full, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            const compact = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try store_testing.setHistoryFloorForTesting(&storage, compact.operation_id, "later /demo", 1);
            try expectHistory(&storage, compact, &retained);
        }
    }.run);
}
