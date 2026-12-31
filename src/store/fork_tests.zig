const std = @import("std");
const change_ring = @import("../change_ring.zig");
const fork_domain = @import("domain/fork.zig");
const Sealed = fork_domain.Sealed;
const Paged = fork_domain.Paged;
const Refusal = fork_domain.Refusal;
const window_positions = fork_domain.window_positions;
const lost_result = fork_domain.lost_result;
const forking = @import("forking.zig");
const store_testing = @import("testing.zig");
const protocol = @import("../protocol.zig");
const Store = @import("Store.zig").Store;
const Faults = @import("Store.zig").Faults;
const fixtures = @import("tests.zig");
const AttemptBinding = @import("Store.zig").AttemptBinding;
const ActionInput = @import("domain/action.zig").ActionExecutionInput;
const action_receipt = @import("../action_receipt.zig");

test "a fork at the first message opens empty, takes no input until sealed, and passes the store check" {
    const Case = struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var configuration = try store_testing.completeConfiguration("fork-config", "", try store_testing.canonicalCwd(std.testing.io, &workspace), "model-a");
            const created = (try storage.configure(&configuration, .{})).accepted.session;
            const source = created.slice();
            try store_testing.submitTestMessage(&storage, &tmp, "fork-first", "fork-first", source, "first");
            _ = (try storage.admitNextModelAttempt(.{})).?;
            const first_at = try store_testing.queryU64(&storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1", .{source});

            const fork = (try forking.openFork(&storage, std.testing.io, source, first_at, .{})).opened;
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM session s JOIN session_origin o ON o.birth_id=s.birth_id WHERE s.session_ref=?1", .{@as([]const u8, &fork)}));
            const import_id = try store_testing.queryU64(&storage, "SELECT import_id FROM session WHERE session_ref=?1", .{@as([]const u8, &fork)});
            const step: @import("domain/history_import.zig").Step = .{ .import_id = import_id, .ordinal = 1 };
            var key: [@TypeOf(step).max_key_bytes]u8 = undefined;
            var item = try store_testing.completeMessage(step.key(&key), &fork, try tmp.dir.createFile(std.testing.io, "foreign-item", .{ .read = true }), "foreign");
            defer item.removeTemporaryContent(std.testing.io) catch unreachable;
            try item.text.file.?.writeStreamingAll(std.testing.io, "foreign");
            try std.testing.expectEqual(.session_importing, (try storage.appendImportedMessage(&item, null, step, .{})).rejected.code);
            try std.testing.expect((try storage.sealHistoryImport(import_id, 1, .{})) == .import_not_found);
            try std.testing.expectEqual(Sealed.pages_remain, try forking.sealFork(&storage, &fork, .{}));
            try std.testing.expectEqual(Paged.complete, try forking.forkPage(&storage, std.testing.io, &fork, window_positions, .{}));
            try std.testing.expectEqual(Paged.complete, try forking.forkPage(&storage, std.testing.io, &fork, window_positions, .{}));
            try std.testing.expectEqual(Sealed.sealed, try forking.sealFork(&storage, &fork, .{}));
            try std.testing.expectEqual(Paged.not_open, try forking.forkPage(&storage, std.testing.io, &fork, window_positions, .{}));
            try std.testing.expectEqual(Sealed.not_open, try forking.sealFork(&storage, &fork, .{}));
            try std.testing.expectEqual(Sealed.not_open, try forking.sealFork(&storage, source, .{}));
            const observed = try storage.inspectSessionForTesting(&fork);
            try std.testing.expect(observed.found);
            try std.testing.expectEqual(0, observed.workspace.len);
            try store_testing.expectChecks(&storage);
            try std.testing.expectEqual(Refusal.message_not_found, (try forking.openFork(&storage, std.testing.io, source, 0, .{})).refused);
            try std.testing.expectEqual(Refusal.session_not_found, (try forking.openFork(&storage, std.testing.io, "zzzzzz", null, .{})).refused);
        }
    };
    try store_testing.forEachEngine(Case.run);
}

fn finishPagesChecked(storage: *Store, fork: []const u8) !void {
    while (true) {
        const page = try forking.forkPage(storage, std.testing.io, fork, 1, .{});
        try store_testing.expectChecks(storage);
        if (page == .complete) return;
        try std.testing.expectEqual(Paged.more, page);
    }
}

fn forkWhole(storage: *Store, source: []const u8, message: ?u64, window: u32) !change_ring.Id {
    const fork = (try forking.openFork(storage, std.testing.io, source, message, .{})).opened;
    while (try forking.forkPage(storage, std.testing.io, &fork, window, .{}) == .more) {}
    try std.testing.expectEqual(Sealed.sealed, try forking.sealFork(storage, &fork, .{}));
    store_testing.expectChecks(storage) catch |err| {
        std.debug.print("fork of {s} at {?d}, window {d}\n", .{ source, message, window });
        return err;
    };
    return fork;
}

const Next = struct { binding: AttemptBinding, request: []const u8 };

fn nextRequest(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, key: []const u8, texts: []const []const u8, buffer: []u8) !Next {
    for (texts, 0..) |text, index| {
        var key_buffer: [64]u8 = undefined;
        const own = try std.fmt.bufPrint(&key_buffer, "{s}-{d}", .{ key, index });
        try store_testing.submitTestMessage(storage, tmp, own, own, session, text);
    }
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqualStrings(session, &binding.session);
    return .{ .binding = binding, .request = try fixtures.renderTestingRequest(storage, binding, buffer) };
}

test "a fork of text turns is given what the source's next call was given at that point" {
    const Case = struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var configuration = try store_testing.completeConfiguration("text-config", "", try store_testing.canonicalCwd(std.testing.io, &workspace), "model-a");
            const created = (try storage.configure(&configuration, .{})).accepted.session;
            const source = created.slice();

            var saved: [3][2048]u8 = undefined;
            var requests: [3][]const u8 = undefined;
            const openings = [3][]const []const u8{ &.{"first"}, &.{ "second", "third" }, &.{"fourth"} };
            var running: AttemptBinding = undefined;
            for (openings, 0..) |texts, at| {
                var key: [16]u8 = undefined;
                const next = try nextRequest(&storage, &tmp, source, try std.fmt.bufPrint(&key, "source-{d}", .{at}), texts, &saved[at]);
                requests[at] = next.request;
                running = next.binding;
                if (at + 1 != openings.len) try fixtures.settleMessagesForTesting(&storage, &tmp, running, 1, false, null);
            }

            const stopped_fork = try forkWhole(&storage, source, null, 3);
            var from_fork: [2048]u8 = undefined;
            var from_source: [2048]u8 = undefined;
            const forked = try nextRequest(&storage, &tmp, &stopped_fork, "stopped-fork", &.{"after"}, &from_fork);
            var stop = try fixtures.completeSessionStop("source-stop", source);
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            const after_stop = try nextRequest(&storage, &tmp, source, "after-stop", &.{"after"}, &from_source);
            try std.testing.expectEqualStrings(after_stop.request, forked.request);
            try fixtures.settleMessagesForTesting(&storage, &tmp, after_stop.binding, 1, false, null);
            try fixtures.settleMessagesForTesting(&storage, &tmp, forked.binding, 1, false, null);

            for ([_]u32{ 1, 3, window_positions }) |window| {
                var nth: u64 = 0;
                for (openings, requests, 0..) |texts, expected, at| {
                    errdefer std.debug.print("opening {d}, window {d}\n", .{ at, window });
                    for (texts) |text| {
                        const message = try store_testing.queryU64(&storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1 ORDER BY session_position LIMIT 1 OFFSET ?2", .{ source, nth });
                        nth += 1;
                        const fork = try forkWhole(&storage, source, message, window);
                        var key: [32]u8 = undefined;
                        const next = try nextRequest(&storage, &tmp, &fork, try std.fmt.bufPrint(&key, "{s}-{d}", .{ text, window }), texts, &from_fork);
                        try std.testing.expectEqualStrings(expected, next.request);
                        try fixtures.settleMessagesForTesting(&storage, &tmp, next.binding, 1, false, null);

                        const again = try forkWhole(&storage, &fork, null, window);
                        const follow = try nextRequest(&storage, &tmp, &again, try std.fmt.bufPrint(&key, "again-{s}-{d}", .{ text, window }), &.{"later"}, &from_fork);
                        const original = try nextRequest(&storage, &tmp, &fork, try std.fmt.bufPrint(&key, "fork-{s}-{d}", .{ text, window }), &.{"later"}, &from_source);
                        try std.testing.expectEqualStrings(original.request, follow.request);
                        try fixtures.settleMessagesForTesting(&storage, &tmp, original.binding, 1, false, null);
                        try fixtures.settleMessagesForTesting(&storage, &tmp, follow.binding, 1, false, null);
                    }
                }
            }
        }
    };
    try store_testing.forEachEngine(Case.run);
}

fn settleText(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding) !void {
    return fixtures.settleMessagesForTesting(storage, tmp, binding, 1, false, null);
}

fn testingCall(comptime id: []const u8, comptime name: []const u8) fixtures.TestingCall {
    return .{
        .item_id = id,
        .name = name,
        .encoded_call_id = id,
        .decoded_call_id = id,
        .encoded_arguments = "{\\\"description\\\":\\\"" ++ id ++ "\\\",\\\"cmd\\\":\\\"true\\\"}",
        .decoded_arguments = "{\"description\":\"" ++ id ++ "\",\"cmd\":\"true\"}",
    };
}

fn masked(arena: std.mem.Allocator, request: []const u8) ![]const u8 {
    const mark = "\"action\":\"";
    var out: std.ArrayList(u8) = .empty;
    var rest = request;
    while (std.mem.indexOf(u8, rest, mark)) |at| {
        try out.appendSlice(arena, rest[0 .. at + mark.len]);
        rest = std.mem.trimStart(u8, rest[at + mark.len ..], "0123456789");
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

const rich_openings = [_][]const []const u8{ &.{"first"}, &.{ "second", "third" }, &.{"fourth"}, &.{"fifth"} };
const first_bound: @import("domain/skills.zig").Bound = .{
    .skills = &.{.{ .name = "demo", .bytes = "demo body" }},
    .agents_md = &.{.{ .directory = "/repo", .text = "root instructions" }},
};

fn sendOpening(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, key: []const u8, opening: usize) !void {
    for (rich_openings[opening]) |text| {
        var key_buffer: [64]u8 = undefined;
        const own = try std.fmt.bufPrint(&key_buffer, "{s}-{s}", .{ key, text });
        if (opening == 0) {
            try store_testing.submitTestMessageBound(storage, tmp, own, own, session, text, first_bound);
        } else if (std.mem.eql(u8, text, "third")) {
            try store_testing.submitTestMessageParts(storage, tmp, own, session, &.{
                .{ .bytes = text, .kind = .text },
                .{ .bytes = @embedFile("../testing/fixtures/input-baseline.jpg"), .kind = .{ .image = .{ .assertion = .jpeg } } },
            });
        } else try store_testing.submitTestMessage(storage, tmp, own, own, session, text);
    }
}

fn admit(storage: *Store, session: []const u8) !AttemptBinding {
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqualStrings(session, &binding.session);
    return binding;
}

fn renderCopy(arena: std.mem.Allocator, storage: *Store, binding: AttemptBinding) ![]const u8 {
    const buffer = try arena.alloc(u8, 256 * 1024);
    return fixtures.renderTestingRequest(storage, binding, buffer);
}

fn personMessage(storage: *Store, session: []const u8, nth: u64) !u64 {
    return store_testing.queryU64(storage, "SELECT session_position FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1 AND source_kind NOT IN (3,4) ORDER BY session_position LIMIT 1 OFFSET ?2", .{ session, nth });
}

fn deleteSession(storage: *Store, session: []const u8) !void {
    inline for (.{
        "DELETE FROM action_value WHERE action_id IN (SELECT action_id FROM action_operation WHERE session_ref=?1)",
        "DELETE FROM model_output_page WHERE operation_id IN (SELECT operation_id FROM model_call WHERE session_ref=?1)",
        "DELETE FROM conversation_entry WHERE session_ref=?1",
        "DELETE FROM context_capture WHERE session_ref=?1",
        "DELETE FROM action_operation WHERE session_ref=?1",
        "DELETE FROM model_output_item WHERE session_ref=?1",
        "DELETE FROM model_call WHERE session_ref=?1",
        "DELETE FROM turn WHERE session_ref=?1",
        "DELETE FROM admission WHERE session_ref=?1",
        "DELETE FROM session_revision WHERE session_ref=?1",
        "DELETE FROM command WHERE target=?1",
        "DELETE FROM session_model_choice WHERE session_ref=?1",
        "DELETE FROM session_state WHERE session_ref=?1",
        "DELETE FROM session_origin WHERE birth_id=(SELECT birth_id FROM session WHERE session_ref=?1)",
        "DELETE FROM session WHERE session_ref=?1",
    }) |sql| try store_testing.handDelete(storage, sql, .{session});
}

test "a fork of a long chat is given what the source was given, and stands without the source" {
    const Case = struct {
        fn run(engine: *store_testing.Case) !void {
            for ([_]u32{ 3, window_positions }) |window| try forks(engine, window);
        }

        fn forks(engine: *store_testing.Case, window: u32) !void {
            errdefer std.debug.print("window {d}\n", .{window});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const created = try fixtures.configureTestSessionWithMode(&storage, "rich-config", "bypass");
            const source = created.slice();
            var sent: [rich_openings.len][]const u8 = undefined;

            try sendOpening(&storage, &tmp, source, "source", 0);
            const first = try admit(&storage, source);
            sent[0] = try renderCopy(arena, &storage, first);
            try store_testing.settleItemsForTesting(&storage, &tmp, first, &.{
                "{\"type\":\"reasoning\",\"id\":\"r1\",\"summary\":[],\"encrypted_content\":\"private\"}",
                "{\"type\":\"message\",\"id\":\"a1\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"one\"}]}",
            }, "one");

            try sendOpening(&storage, &tmp, source, "source", 1);
            const second = try admit(&storage, source);
            sent[1] = try renderCopy(arena, &storage, second);
            try fixtures.settleCallsForTesting(&storage, &tmp, second, "rich-calls", &.{
                testingCall("foreground", "bash"),
                testingCall("running", "bash"),
                testingCall("finishing", "bash"),
                testingCall("rejected", "no_such_tool"),
            });
            var after: [64 * 1024]u8 = undefined;
            {
                const fork = try forkWhole(&storage, source, null, window);
                try store_testing.submitTestMessage(&storage, &tmp, "waiting-fork", "waiting-fork", &fork, "after");
                const binding = try admit(&storage, &fork);
                try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s};after", .{sent[1]}), try fixtures.renderTestingRequest(&storage, binding, &after));
                try settleText(&storage, &tmp, binding);
            }

            var inputs: [3]ActionInput = undefined;
            var actions: [3]@import("domain/action.zig").ActionAttemptBinding = undefined;
            for (&actions, &inputs) |*action, *input|
                action.* = (try storage.admitNextBash(.fromFree(3, true), 30_000, .{}, input)).?.permit.binding;
            const held = (try storage.publishActionValueFrom(actions[1].session, inputs[1].sender_handle.slice(), "held", "before background", .{})).accepted;
            try std.testing.expect(held.admission_id == null);
            for ([_]usize{ 1, 2 }) |at| {
                var command: @import("../command_input.zig").ActionBackgroundCommand = .{ .action_id = actions[at].action_id };
                try command.session.set(source);
                try command.key.set(if (at == 1) "background-running" else "background-finishing");
                try std.testing.expect(storage.backgroundAction(.{ .command = &command }, .{}) == .accepted);
            }
            _ = try storage.settleActionAttempt(actions[0], .succeeded, "foreground done", .{});
            try std.testing.expect((try storage.publishActionValueFrom(actions[2].session, inputs[2].sender_handle.slice(), "kept", "published by finishing", .{})) == .accepted);
            const continuation = try admit(&storage, source);
            try settleText(&storage, &tmp, continuation);
            _ = try storage.settleActionAttempt(actions[2], .succeeded, "finishing done", .{});
            try settleText(&storage, &tmp, try admit(&storage, source));

            try sendOpening(&storage, &tmp, source, "source", 2);
            const fourth = try admit(&storage, source);
            sent[2] = try renderCopy(arena, &storage, fourth);
            try storage.settleModelAttemptFailure(fourth, .{ .uncorrelated = "provider_context_overflow" }, .context_overflow, .{});
            try store_testing.settleCompactionForTesting(&storage, &tmp, try admit(&storage, source), &.{.compaction});
            try settleText(&storage, &tmp, try admit(&storage, source));

            try sendOpening(&storage, &tmp, source, "source", 3);
            const fifth = try admit(&storage, source);
            sent[3] = try renderCopy(arena, &storage, fifth);

            var receipt_bytes: action_receipt.Bytes = undefined;
            const receipt = action_receipt.format(actions[1].action_id, &receipt_bytes);
            var last: AttemptBinding = undefined;
            var last_fork: change_ring.Id = undefined;
            var message: u64 = 0;
            for (rich_openings, 0..) |texts, opening| {
                for (texts) |_| {
                    errdefer std.debug.print("message {d}\n", .{message});
                    const fork = try forkWhole(&storage, source, try personMessage(&storage, source, message), window);
                    var key: [32]u8 = undefined;
                    try sendOpening(&storage, &tmp, &fork, try std.fmt.bufPrint(&key, "fork{d}-{d}", .{ message, window }), opening);
                    last = try admit(&storage, &fork);
                    last_fork = fork;
                    const expected = try std.mem.replaceOwned(u8, arena, sent[opening], receipt, lost_result);
                    try std.testing.expectEqualStrings(try masked(arena, expected), try masked(arena, try renderCopy(arena, &storage, last)));
                    message += 1;
                    if (message < 5) try settleText(&storage, &tmp, last);
                }
            }
            try store_testing.expectChecks(&storage);
            try settleText(&storage, &tmp, last);

            try std.testing.expect((try storage.publishActionValueFrom(actions[1].session, inputs[1].sender_handle.slice(), "late", "published while running", .{})) == .accepted);
            try settleText(&storage, &tmp, fifth);
            try settleText(&storage, &tmp, try admit(&storage, source));
            const late = try forkWhole(&storage, source, null, window);
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value v JOIN action_operation a ON a.action_id=v.action_id WHERE a.session_ref=?1 AND v.admission_id IS NOT NULL", .{@as([]const u8, &late)}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE session_ref=?1 AND background_position IS NOT NULL AND resolution_code='indeterminate'", .{@as([]const u8, &late)}));
            const saved = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE session_ref=?1 AND resolution_code='indeterminate'", .{@as([]const u8, &late)});
            try expectAction(&storage, &late, saved, &.{ "before background", "published while running" }, lost_result);
            const again = try forkWhole(&storage, &last_fork, null, window);
            try store_testing.submitTestMessage(&storage, &tmp, "again", "again", &again, "later");
            const again_call = try admit(&storage, &again);
            const stands = try renderCopy(arena, &storage, again_call);
            try std.testing.expect(std.mem.endsWith(u8, stands, ";later"));
            try deleteSession(&storage, source);
            try deleteSession(&storage, &last_fork);
            try store_testing.expectChecks(&storage);
            try std.testing.expectEqualStrings(stands, try renderCopy(arena, &storage, again_call));
        }
    };
    try store_testing.forEachEngine(Case.run);
}

fn startBackground(storage: *Store, tmp: *std.testing.TmpDir, input: *ActionInput) !@import("domain/action.zig").ActionAttemptBinding {
    const created = try fixtures.configureTestSessionWithMode(storage, "background-config", "bypass");
    const source = created.slice();
    try store_testing.submitTestMessage(storage, tmp, "go", "go", source, "go");
    try fixtures.settleCallsForTesting(storage, tmp, try admit(storage, source), "background-call", &.{testingCall("background", "bash")});
    const action = (try storage.admitNextBash(.fromFree(3, true), 30_000, .{}, input)).?.permit.binding;
    var command: @import("../command_input.zig").ActionBackgroundCommand = .{ .action_id = action.action_id };
    try command.session.set(source);
    try command.key.set("background");
    try std.testing.expect(storage.backgroundAction(.{ .command = &command }, .{}) == .accepted);
    return action;
}

fn expectAction(storage: *Store, fork: []const u8, action: u64, values: []const []const u8, result: []const u8) !void {
    const read = @import("../action_read.zig");
    var answer: read.Read = undefined;
    try storage.readAction(&.{ .session = try .from(fork), .action_id = action }, &answer);
    try std.testing.expectEqualStrings(result, answer.status.resolved.window.text.slice());
    try std.testing.expectEqual(values.len, answer.values.count);
    for (values, answer.values.items[0..answer.values.count], 1..) |text, item, ordinal| {
        try std.testing.expectEqual(ordinal, item.ordinal);
        try std.testing.expectEqualStrings(text, answer.values.bytes[item.start..][0..item.length]);
    }
}

const Background = struct { publishes: bool, settles: bool, heard: bool, cut: enum { idle, message, running } };

test "a fork keeps background values and promises delivery only for a projected final notice" {
    const Case = struct {
        fn run(engine: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |publishes| for (std.enums.values(@FieldType(Background, "cut"))) |cut| for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ true, true } }) |end| {
                const background: Background = .{ .publishes = publishes, .settles = end[0], .heard = end[1], .cut = cut };
                errdefer std.debug.print("{any}\n", .{background});
                try forked(engine, background);
            };
        }

        fn forked(engine: *store_testing.Case, background: Background) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var input: ActionInput = undefined;
            const action = try startBackground(&storage, &tmp, &input);
            const source: []const u8 = &action.session;
            if (background.publishes)
                try std.testing.expect((try storage.publishActionValueFrom(action.session, input.sender_handle.slice(), "value", "shown value", .{})) == .accepted);
            try settleText(&storage, &tmp, try admit(&storage, source));

            const unheard_while_running = background.settles and !background.heard and background.cut == .running;
            if (background.settles and !unheard_while_running) _ = try storage.settleActionAttempt(action, .succeeded, "the result", .{});
            if (background.heard) try settleText(&storage, &tmp, try admit(&storage, source));
            if (background.cut != .idle) {
                try store_testing.submitTestMessage(&storage, &tmp, "busy", "busy", source, "busy");
                _ = try admit(&storage, source);
            }
            if (unheard_while_running) _ = try storage.settleActionAttempt(action, .succeeded, "the result", .{});

            const fork = try forkWhole(&storage, source, if (background.cut == .message) try personMessage(&storage, source, 1) else null, 3);
            const settled = background.settles and !unheard_while_running;
            const kept = background.publishes or background.heard;
            const fork_ref: []const u8 = &fork;
            const row = "SELECT count(*) FROM action_operation WHERE session_ref=?1 AND ";
            try std.testing.expectEqual(@as(u64, @intFromBool(kept)), try store_testing.queryU64(&storage, row ++ "background_position IS NOT NULL", .{fork_ref}));
            try std.testing.expectEqual(@as(u64, @intFromBool(settled)), try store_testing.queryU64(&storage, row ++ "resolution_code='succeeded'", .{fork_ref}));
            try std.testing.expectEqual(@as(u64, @intFromBool(!settled)), try store_testing.queryU64(&storage, row ++ "resolution_code='indeterminate'", .{fork_ref}));

            var receipt_bytes: action_receipt.Bytes = undefined;
            const renewed = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE session_ref=?1", .{fork_ref});
            try std.testing.expect(renewed != action.action_id);
            try expectAction(&storage, fork_ref, renewed, if (background.publishes) &.{"shown value"} else &.{}, if (settled) "the result" else lost_result);
            const receipt = action_receipt.format(renewed, &receipt_bytes);
            if (background.settles and !background.heard and background.cut == .idle) try settleText(&storage, &tmp, try admit(&storage, source));
            try store_testing.submitTestMessage(&storage, &tmp, "after", "after", &fork, "after");
            const request = try renderCopy(arena, &storage, try admit(&storage, &fork));
            errdefer std.debug.print("{s}\n", .{request});
            try std.testing.expectEqual(background.heard, std.mem.indexOf(u8, request, receipt) != null);
            try std.testing.expectEqual(background.heard, std.mem.indexOf(u8, request, action_receipt.note) != null);
            try std.testing.expectEqual(kept and settled and !background.heard, std.mem.indexOf(u8, request, "has a saved result") != null);
            if (kept) {
                const id = try std.fmt.allocPrint(arena, "\"action\":\"{d}\"", .{renewed});
                try std.testing.expect(std.mem.indexOf(u8, request, id) != null);
            }
            try std.testing.expectEqual(!settled, std.mem.indexOf(u8, request, "kept running in the original chat") != null);
            try std.testing.expectEqual(settled and (background.heard or !kept), std.mem.indexOf(u8, request, "the result") != null);
            try std.testing.expectEqual(!settled and !kept, std.mem.indexOf(u8, request, lost_result) != null);
            try std.testing.expectEqual(background.publishes, std.mem.indexOf(u8, request, "shown value") != null);
        }
    };
    try store_testing.forEachEngine(Case.run);
}

fn rowsOf(storage: *Store, session: []const u8) !u64 {
    return store_testing.queryU64(storage, "SELECT (SELECT count(*) FROM conversation_entry WHERE session_ref=?1)+(SELECT count(*) FROM model_call WHERE session_ref=?1)+" ++
        "(SELECT count(*) FROM action_operation WHERE session_ref=?1)+(SELECT count(*) FROM admission WHERE session_ref=?1)+(SELECT count(*) FROM turn WHERE session_ref=?1)", .{session});
}

test "a fork finishes after a reopened Store, repeated steps and a failed commit" {
    const Case = struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const created = try fixtures.configureTestSessionWithMode(&storage, "crash-config", "bypass");
            const source = created.slice();
            try store_testing.submitTestMessage(&storage, &tmp, "go", "go", source, "go");
            try fixtures.settleCallsForTesting(&storage, &tmp, try admit(&storage, source), "crash-call", &.{testingCall("crash", "bash")});
            var input: ActionInput = undefined;
            const action = (try storage.admitNextBash(.fromFree(3, true), 30_000, .{}, &input)).?.permit.binding;
            _ = try storage.settleActionAttempt(action, .succeeded, "done", .{});
            try settleText(&storage, &tmp, try admit(&storage, source));
            try store_testing.submitTestMessage(&storage, &tmp, "more", "more", source, "more");
            try settleText(&storage, &tmp, try admit(&storage, source));

            const failing: Faults = .{ .before_commit = true };
            const sessions = "SELECT count(*) FROM session";
            const before = try store_testing.queryU64(&storage, sessions, .{});
            try std.testing.expectError(error.InjectedCommitFailure, forking.openFork(&storage, std.testing.io, source, null, failing));
            try std.testing.expectEqual(before, try store_testing.queryU64(&storage, sessions, .{}));
            const fork = (try forking.openFork(&storage, std.testing.io, source, null, .{})).opened;

            try std.testing.expectError(error.InjectedCommitFailure, forking.forkPage(&storage, std.testing.io, &fork, 3, failing));
            try std.testing.expectEqual(@as(u64, 0), try rowsOf(&storage, &fork));
            try std.testing.expectEqual(Paged.more, try forking.forkPage(&storage, std.testing.io, &fork, 3, .{}));

            try store_testing.expectChecks(&storage);
            try storage.close();
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            try store_testing.expectChecks(&storage);
            try finishPagesChecked(&storage, &fork);
            const copied = try rowsOf(&storage, &fork);
            try std.testing.expectEqual(Paged.complete, try forking.forkPage(&storage, std.testing.io, &fork, 3, .{}));
            try std.testing.expectEqual(copied, try rowsOf(&storage, &fork));

            try std.testing.expectError(error.InjectedCommitFailure, forking.sealFork(&storage, &fork, failing));
            try std.testing.expectEqual(Sealed.sealed, try forking.sealFork(&storage, &fork, .{}));
            try std.testing.expectEqual(Sealed.not_open, try forking.sealFork(&storage, &fork, .{}));
            try std.testing.expectEqual(Paged.not_open, try forking.forkPage(&storage, std.testing.io, &fork, 3, .{}));
            try std.testing.expectEqual(copied, try rowsOf(&storage, &fork));
            try store_testing.expectChecks(&storage);

            var from_fork: [4096]u8 = undefined;
            var from_source: [4096]u8 = undefined;
            const original = try nextRequest(&storage, &tmp, source, "source-after", &.{"after"}, &from_source);
            try settleText(&storage, &tmp, original.binding);
            const forked = try nextRequest(&storage, &tmp, &fork, "fork-after", &.{"after"}, &from_fork);
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            try std.testing.expectEqualStrings(try masked(arena_state.allocator(), original.request), try masked(arena_state.allocator(), forked.request));
        }
    };
    try store_testing.forEachEngine(Case.run);
}

test "a fork copies the skill a steered message named when a page ends between them" {
    const Case = struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const created = try fixtures.configureTestSessionWithMode(&storage, "steered-config", "bypass");
            const source = created.slice();
            try store_testing.submitTestMessage(&storage, &tmp, "go", "go", source, "go");
            const first = try admit(&storage, source);
            try store_testing.submitTestMessage(&storage, &tmp, "plain", "plain", source, "plain");
            try store_testing.submitTestMessageBound(&storage, &tmp, "skilled", "skilled", source, "skilled", first_bound);
            try settleText(&storage, &tmp, first);
            try settleText(&storage, &tmp, try admit(&storage, source));

            const fork = try forkWhole(&storage, source, null, 1);
            try store_testing.submitTestMessage(&storage, &tmp, "after", "after", source, "after");
            const original = try admit(&storage, source);
            const expected = try renderCopy(arena, &storage, original);
            try settleText(&storage, &tmp, original);
            try store_testing.submitTestMessage(&storage, &tmp, "after-fork", "after-fork", &fork, "after");
            try std.testing.expectEqualStrings(expected, try renderCopy(arena, &storage, try admit(&storage, &fork)));
        }
    };
    try store_testing.forEachEngine(Case.run);
}

fn expectStoppedActivity(storage: *Store, fork: []const u8, original: AttemptBinding) !void {
    const pageFor = @import("Store.zig").activityPageForTesting;
    var request: protocol.ActivityPage = .{ .view = .raw, .kinds = .initMany(&.{ .user, .model_call, .stop, .turn_ended }) };
    try request.session.set(fork);
    const page = try pageFor(storage, request);
    try std.testing.expectEqual(4, page.count);
    try std.testing.expect(!page.more);
    try std.testing.expect(page.items[0].value == .user and page.items[1].value == .model_call and page.items[2].value == .stop and page.items[3].value == .turn_ended);
    const user = page.items[0].value.user;
    const call = page.items[1].value.model_call;
    const stop = page.items[2].value.stop;
    const ended = page.items[3].value.turn_ended;
    try std.testing.expectEqualStrings("interrupted", call.status.slice());
    try std.testing.expectEqual(page.items[1].position + 1, page.items[2].position);
    try std.testing.expectEqual(page.items[2].position + 1, page.items[3].position);
    try std.testing.expect(page.end >= page.items[3].position);
    try std.testing.expect(ended.turn != original.turn_id and ended.operation != original.operation_id);
    try std.testing.expectEqual(ended.operation, call.operation);
    try std.testing.expectEqual(ended.turn, user.turn.?);
    try std.testing.expectEqual(user.turn, stop.turn);
    try std.testing.expectEqual(user.admission, stop.cutoff);
    try std.testing.expectEqual(.completed, stop.completion);
    try std.testing.expectEqual(.stopped, ended.ending);

    request.limit = 1;
    for (page.items[0..page.count], 0..) |*item, i| {
        const single = try pageFor(storage, request);
        try std.testing.expectEqual(1, single.count);
        try std.testing.expectEqual(i + 1 < page.count, single.more);
        try std.testing.expectEqual(item.position, single.items[0].position);
        try std.testing.expectEqual(item.ordinal, single.items[0].ordinal);
        try std.testing.expectEqual(std.meta.activeTag(item.value), std.meta.activeTag(single.items[0].value));
        const address: protocol.ReadActivityContent = .{ .session = request.session, .position = item.position, .ordinal = item.ordinal };
        switch (item.value) {
            .model_call => try std.testing.expectEqual(call.tools.?, (try storage.openActivityBody(&address)).tool_set),
            .user => _ = try storage.openActivityContent(&address),
            .stop, .turn_ended => try std.testing.expectError(error.ContentNotFound, storage.openActivityBody(&address)),
            else => return error.UnexpectedActivity,
        }
        request.position = item.position;
        request.ordinal = item.ordinal;
    }
    request.position = 0;
    request.ordinal = null;
    request.kinds = .initOne(.stop);
    request.end = page.items[2].position;
    const prefix = try pageFor(storage, request);
    try std.testing.expectEqual(.pending, prefix.items[0].value.stop.completion);
}

test "a fork gives a running call, its stop and its ending distinct Activity addresses even when the source then stops" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const source = try fixtures.configureTestSessionWithMode(&storage, "running-config", "bypass");
            try store_testing.submitTestMessage(&storage, &tmp, "start", "start", source.slice(), "start");
            const original = try admit(&storage, source.slice());
            const running = try forkWhole(&storage, source.slice(), null, 1);
            try expectStoppedActivity(&storage, &running, original);
            const opened = (try forking.openFork(&storage, std.testing.io, source.slice(), null, .{})).opened;
            var stop = try fixtures.completeSessionStop("stop-later", source.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expectEqual(Paged.complete, try forking.forkPage(&storage, std.testing.io, &opened, window_positions, .{}));
            try std.testing.expectEqual(Sealed.sealed, try forking.sealFork(&storage, &opened, .{}));
            try expectStoppedActivity(&storage, &opened, original);
            try store_testing.expectChecks(&storage);
        }
    }.run);
}

test "a fork preserves the Turn selected by a Session stop across page boundaries" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const source = try fixtures.configureTestSessionWithMode(&storage, "stopped-config", "bypass");
            try store_testing.submitTestMessage(&storage, &tmp, "start", "start", source.slice(), "start");
            const original = try admit(&storage, source.slice());
            var stop = try fixtures.completeSessionStop("stop-first", source.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            for ([_]u32{ 1, window_positions }) |window| {
                const fork = try forkWhole(&storage, source.slice(), null, window);
                try expectStoppedActivity(&storage, &fork, original);
            }
        }
    }.run);
}

test "a fork refuses a gone source before the first page, between pages and before sealing" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const source = try fixtures.configureTestSessionWithMode(&storage, "gone-config", "bypass");
            try store_testing.submitTestMessage(&storage, &tmp, "start", "start", source.slice(), "start");
            try settleText(&storage, &tmp, try admit(&storage, source.slice()));
            var forks: [3]change_ring.Id = undefined;
            for (&forks) |*fork| fork.* = (try forking.openFork(&storage, std.testing.io, source.slice(), null, .{})).opened;
            const first_message = try personMessage(&storage, source.slice(), 0);
            try std.testing.expectEqual(Paged.more, try forking.forkPage(&storage, std.testing.io, &forks[1], @intCast(first_message), .{}));
            try std.testing.expect(try rowsOf(&storage, &forks[1]) > 0);
            try store_testing.expectChecks(&storage);
            try std.testing.expectEqual(Paged.complete, try forking.forkPage(&storage, std.testing.io, &forks[2], window_positions, .{}));
            try store_testing.expectChecks(&storage);
            try deleteSession(&storage, source.slice());
            try store_testing.expectChecks(&storage);
            try storage.close();
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            try store_testing.expectChecks(&storage);
            const progress = "SELECT import_next_ordinal FROM session WHERE session_ref=?1 AND import_sealed_at IS NULL";
            for (&forks) |*fork| {
                const cursor = try store_testing.queryU64(&storage, progress, .{@as([]const u8, fork)});
                try std.testing.expectEqual(Paged.gone, try forking.forkPage(&storage, std.testing.io, fork, window_positions, .{}));
                try std.testing.expectEqual(Sealed.gone, try forking.sealFork(&storage, fork, .{}));
                try std.testing.expectEqual(cursor, try store_testing.queryU64(&storage, progress, .{@as([]const u8, fork)}));
            }
        }
    }.run);
}

fn setCompactionTrigger(storage: *Store, session: []const u8, trigger: []const u8) !void {
    var patch: @import("../wire_request.zig").ConfigureCommand = .{};
    try patch.key.set(trigger);
    try patch.session.set(session);
    patch.configuration.compaction_trigger.state = .value;
    try patch.configuration.compaction_trigger.value.set(trigger);
    try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
}

fn proactiveCompaction(storage: *Store, tmp: *std.testing.TmpDir) !AttemptBinding {
    const source = try store_testing.configureTestSession(storage, "compact-config");
    const session = source.slice();
    try store_testing.submitTestMessage(storage, tmp, "original", "original", session, "original");
    try storage.settleModelAttemptFailure(try admit(storage, session), .{ .uncorrelated = "network" }, .ordinary, .{});
    try setCompactionTrigger(storage, session, "1");
    try store_testing.submitTestMessage(storage, tmp, "pending", "pending", session, "pending first");
    try store_testing.submitTestMessage(storage, tmp, "later", "later", session, "pending second");
    const compact = try admit(storage, session);
    try std.testing.expectEqual(.compaction, try storage.modelOperationKind(compact));
    try std.testing.expectEqual(@as(u64, 2), (try storage.inspectSessionForTesting(session)).pending_messages);
    return compact;
}

const Trigger = enum { value, final };

fn checkCompactionInput(storage: *Store, fork: []const u8, original: u64, trigger: Trigger) !void {
    var request: protocol.ActivityPage = .{ .view = .raw, .kinds = .initOne(.received) };
    try request.session.set(fork);
    const page = try @import("Store.zig").activityPageForTesting(storage, request);
    try std.testing.expectEqual(1, page.count);
    const message = page.items[0].value.received;
    try std.testing.expectEqual(.excluded, message.state);
    try std.testing.expect(message.turn == null);
    const action = message.origin.action;
    try std.testing.expect(action != original);
    try expectAction(storage, fork, action, if (trigger == .value) &.{"trigger value"} else &.{}, if (trigger == .value) lost_result else "trigger result");
    try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(fork)).pending_messages);
}

fn forkCompaction(trigger: Trigger, engine: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    var input: ActionInput = undefined;
    const action = try startBackground(&storage, &tmp, &input);
    const session: []const u8 = &action.session;
    try settleText(&storage, &tmp, try admit(&storage, session));
    try setCompactionTrigger(&storage, session, "1");
    switch (trigger) {
        .value => try std.testing.expect((try storage.publishActionValueFrom(action.session, input.sender_handle.slice(), "first", "trigger value", .{})) == .accepted),
        .final => _ = try storage.settleActionAttempt(action, .succeeded, "trigger result", .{}),
    }
    const compact = try admit(&storage, session);
    try std.testing.expectEqual(.compaction, try storage.modelOperationKind(compact));
    try std.testing.expectEqual(@as(u64, 1), (try storage.inspectSessionForTesting(session)).pending_messages);
    const small = (try forking.openFork(&storage, std.testing.io, session, null, .{})).opened;
    const normal = (try forking.openFork(&storage, std.testing.io, session, null, .{})).opened;
    try finishPagesChecked(&storage, &small);
    try checkCompactionInput(&storage, &small, action.action_id, trigger);
    try std.testing.expectEqual(Sealed.sealed, try forking.sealFork(&storage, &small, .{}));

    if (trigger == .value) _ = try storage.settleActionAttempt(action, .succeeded, "late result", .{});
    try store_testing.settleCompactionForTesting(&storage, &tmp, compact, &.{.compaction});
    _ = try admit(&storage, session);
    try std.testing.expectEqual(Paged.complete, try forking.forkPage(&storage, std.testing.io, &normal, window_positions, .{}));
    try store_testing.expectChecks(&storage);
    try checkCompactionInput(&storage, &normal, action.action_id, trigger);
    try std.testing.expectEqual(Sealed.sealed, try forking.sealFork(&storage, &normal, .{}));
    const advanced = (try forking.openFork(&storage, std.testing.io, session, null, .{})).opened;
    var request: protocol.ActivityPage = .{ .view = .raw, .kinds = .initOne(.received) };
    try request.session.set(&advanced);
    var before_projection = false;
    while (true) {
        const more = try forking.forkPage(&storage, std.testing.io, &advanced, 1, .{});
        try store_testing.expectChecks(&storage);
        const page = try @import("Store.zig").activityPageForTesting(&storage, request);
        if (more == .complete) {
            try std.testing.expectEqual(@as(usize, if (trigger == .value) 2 else 1), page.count);
            for (page.items[0..page.count]) |*item| try std.testing.expectEqual(.applied, item.value.received.state);
            break;
        }
        try std.testing.expectEqual(Paged.more, more);
        if (page.count != 0 and page.items[0].value.received.turn == null) before_projection = true;
    }
    try std.testing.expect(before_projection);
    try std.testing.expectEqual(Sealed.sealed, try forking.sealFork(&storage, &advanced, .{}));
    try deleteSession(&storage, session);
    try store_testing.expectChecks(&storage);
    for ([_]change_ring.Id{ small, normal }) |copy| try checkCompactionInput(&storage, &copy, action.action_id, trigger);
    try std.testing.expect(try storage.admitNextModelAttempt(.{}) == null);
    const again = try forkWhole(&storage, &normal, null, window_positions);
    try setCompactionTrigger(&storage, &again, "1000000");
    var buffer: [4096]u8 = undefined;
    const next = try nextRequest(&storage, &tmp, &again, "next", &.{"new input"}, &buffer);
    try std.testing.expect(std.mem.indexOf(u8, next.request, "trigger") == null);
    try std.testing.expect(std.mem.indexOf(u8, next.request, "late result") == null);
    try std.testing.expect(std.mem.indexOf(u8, next.request, action_receipt.note) == null);
    try std.testing.expectEqual(trigger == .value, std.mem.indexOf(u8, next.request, "kept running in the original chat") != null);
}

test "a published value that opens proactive compaction stays readable and excluded on fork pages" {
    try store_testing.forEachEngineWith(.{Trigger.value}, forkCompaction);
}

test "a final notice that opens proactive compaction stays readable and excluded on fork pages" {
    try store_testing.forEachEngineWith(.{Trigger.final}, forkCompaction);
}

test "a fork across a failed compaction excludes its queued input until the next Turn projects it" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const compact = try proactiveCompaction(&storage, &tmp);
            const session: []const u8 = &compact.session;
            try storage.settleModelAttemptFailure(compact, .{ .uncorrelated = "network" }, .ordinary, .{});
            try std.testing.expectEqual(@as(u64, 2), (try storage.inspectSessionForTesting(session)).pending_messages);
            const before = try forkWhole(&storage, session, null, 1);
            try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(&before)).pending_messages);
            try setCompactionTrigger(&storage, session, "1000000");
            const next = try admit(&storage, session);
            try std.testing.expect(next.turn_id != compact.turn_id);
            try std.testing.expectEqual(.assistant_response, try storage.modelOperationKind(next));
            for ([_]u32{ 1, window_positions }) |window| {
                const after = try forkWhole(&storage, session, null, window);
                try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry WHERE session_ref=?1 AND entry_kind=1", .{@as([]const u8, &after)}));
            }
        }
    }.run);
}

test "a fork during proactive compaction keeps its first admission without queuing the pending messages" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const compact = try proactiveCompaction(&storage, &tmp);
            const session: []const u8 = &compact.session;
            try store_testing.expectChecks(&storage);

            const fork = (try forking.openFork(&storage, std.testing.io, session, null, .{})).opened;
            try std.testing.expectEqual(Paged.complete, try forking.forkPage(&storage, std.testing.io, &fork, window_positions, .{}));
            const target: []const u8 = &fork;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(
                &storage,
                "SELECT count(*) FROM turn t JOIN admission a ON a.admission_id=t.first_admission_id AND a.session_ref=t.session_ref " ++
                    "JOIN model_call o ON o.operation_id=t.operation_id AND o.turn_id=t.turn_id " ++
                    "WHERE t.session_ref=?1 AND o.purpose=1 AND o.resolution_code='interrupted' AND a.content_id=(SELECT content_id FROM admission WHERE command_key='pending')",
                .{target},
            ));
            try store_testing.expectChecks(&storage);
            try std.testing.expectEqual(Sealed.sealed, try forking.sealFork(&storage, target, .{}));
            try std.testing.expectEqual(@as(u64, 2), (try storage.inspectSessionForTesting(session)).pending_messages);
            try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(target)).pending_messages);
            const advancing = (try forking.openFork(&storage, std.testing.io, session, null, .{})).opened;
            try store_testing.settleCompactionForTesting(&storage, &tmp, compact, &.{.compaction});
            _ = try admit(&storage, session);
            try finishPagesChecked(&storage, &advancing);
            try std.testing.expectEqual(Sealed.sealed, try forking.sealFork(&storage, &advancing, .{}));
            try deleteSession(&storage, session);
            try store_testing.expectChecks(&storage);
            try storage.close();
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            try store_testing.expectChecks(&storage);
            for ([_]change_ring.Id{ fork, advancing }) |copy| {
                var request: protocol.ActivityPage = .{ .view = .raw, .kinds = .initOne(.admission) };
                try request.session.set(&copy);
                const activity = try @import("Store.zig").activityPageForTesting(&storage, request);
                try std.testing.expectEqual(2, activity.count);
                try std.testing.expectEqual(.applied, activity.items[0].value.admission.state);
                try std.testing.expectEqual(.excluded, activity.items[1].value.admission.state);
                try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(&copy)).pending_messages);
            }
            try std.testing.expect(try storage.admitNextModelAttempt(.{}) == null);
            var buffer: [4096]u8 = undefined;
            const next = try nextRequest(&storage, &tmp, target, "next", &.{"new input"}, &buffer);
            try std.testing.expect(std.mem.indexOf(u8, next.request, "pending") == null);
        }
    }.run);
}

test "a fork before steering stops the unfinished Turn and keeps its answered call" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const source = try fixtures.configureTestSessionWithMode(&storage, "steer-stop-config", "bypass");
            try store_testing.submitTestMessage(&storage, &tmp, "start", "start", source.slice(), "start");
            const first = try admit(&storage, source.slice());
            try store_testing.submitTestMessage(&storage, &tmp, "steer", "steer", source.slice(), "steer");
            try settleText(&storage, &tmp, first);
            const waiting = try forkWhole(&storage, source.slice(), null, 1);
            const continuation = try admit(&storage, source.slice());
            try std.testing.expectEqual(first.turn_id, continuation.turn_id);
            try settleText(&storage, &tmp, continuation);
            const message = try personMessage(&storage, source.slice(), 1);
            const before = try forkWhole(&storage, source.slice(), message, window_positions);
            for ([_]change_ring.Id{ waiting, before }) |fork| {
                var request: protocol.ActivityPage = .{ .kinds = .initMany(&.{ .model_call, .stop, .turn_ended }) };
                try request.session.set(&fork);
                const page = try @import("Store.zig").activityPageForTesting(&storage, request);
                try std.testing.expectEqual(3, page.count);
                try std.testing.expectEqualStrings("answer", page.items[0].value.model_call.status.slice());
                const ended = page.items[2].value.turn_ended;
                try std.testing.expectEqual(ended.turn, page.items[1].value.stop.turn.?);
                try std.testing.expectEqual(.stopped, ended.ending);
            }
        }
    }.run);
}
