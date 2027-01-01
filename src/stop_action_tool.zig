const std = @import("std");
const core = @import("core_tools.zig");
const storage = @import("store.zig");
const action_read = @import("action_read.zig");
const host_reply = @import("host_reply.zig");
const protocol = @import("protocol.zig");

pub const Next = union(enum) { refused: []const u8, done, read };

pub fn afterStop(stopped: anytype) Next {
    return switch (stopped) {
        .not_found => .{ .refused = "action names no Action in your own Session" },
        .invalid_target => .{ .refused = "an Action cannot stop itself" },
        .selected, .pending => .done,
        .final => .read,
    };
}

pub const Parsed = union(enum) { action: u64, rejected: []const u8 };

pub fn parse(arena: std.mem.Allocator, bytes: []const u8) !Parsed {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .rejected = "expected an object containing only action" },
    };
    if (root != .object or root.object.count() != 1 or !root.object.contains("action")) return .{ .rejected = "expected an object containing only action" };
    var arguments: core.StopAction = undefined;
    const check = try core.checkStopAction(arena, bytes, &arguments);
    if (check == .rejected) return .{ .rejected = check.rejected };
    return .{ .action = arguments.action };
}

pub fn render(arena: std.mem.Allocator, result: *action_read.Read) ![]const u8 {
    const rendered = try arena.alloc(u8, protocol.action_read_reply.max_bytes);
    var writer: std.Io.Writer = .fixed(rendered);
    try host_reply.renderActionRead(.{ .writer = &writer }, result);
    return writer.buffered();
}

pub fn refusal(arena: std.mem.Allocator, reason: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "Rui could not stop the Action: {s}.", .{reason});
}

fn queueCallsForTesting(database: *storage.Store, tmp: *std.testing.TmpDir, arena: std.mem.Allocator, binding: storage.AttemptBinding, prefix: []const u8, name: []const u8, arguments: []const []const u8) !void {
    const items = try arena.alloc(storage.TestingCall, arguments.len);
    for (items, arguments, 0..) |*item, text, ordinal| {
        const id = try std.fmt.allocPrint(arena, "{s}-{d}", .{ prefix, ordinal });
        const encoded = try std.json.Stringify.valueAlloc(arena, text, .{});
        item.* = .{ .item_id = id, .name = name, .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = text };
    }
    try storage.settleCallsForTesting(database, tmp, binding, prefix, items);
}

test "stop_action cancellation races do not fence the Store" {
    try storage.testing.forEachEngine(struct {
        fn check(case: *storage.testing.Case) !void {
            for ([_]enum { stop, archive }{ .stop, .archive }) |mode| {
                for ([_]enum { before_selection, after_selection, after_stop_selection }{ .before_selection, .after_selection, .after_stop_selection }) |phase| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var database: storage.Store = undefined;
                    try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
                    defer database.close() catch unreachable;
                    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer arena_state.deinit();
                    const arena = arena_state.allocator();
                    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                    const workspace = try storage.testingCanonicalCwd(std.testing.io, &workspace_buffer);
                    var configure = try storage.testingCompleteConfiguration("stale-stop", "", workspace, "model-a");
                    configure.configuration.tools = try .of(&.{ "bash", "stop_action" });
                    configure.configuration.permission_mode.state = .value;
                    try configure.configuration.permission_mode.value.set("bypass");
                    const session = (try database.configure(&configure, .{})).accepted.session;
                    try storage.testingSubmitMessage(&database, &tmp, "stale-task", "stale-task", session.slice(), "run");
                    const first = (try database.admitNextModelAttempt(.{})).?.permit.binding;
                    try queueCallsForTesting(&database, &tmp, arena, first, "target", "bash", &.{"{\"cmd\":\"true\",\"description\":\"Held\"}"});
                    const target = try storage.testing.queryU64(&database, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{first.operation_id});
                    var background: @import("command_input.zig").ActionBackgroundCommand = .{ .session = session, .action_id = target };
                    try background.key.set("stale-background");
                    try std.testing.expect(database.backgroundAction(.{ .command = &background }, .{}) == .accepted);
                    const second = (try database.admitNextModelAttempt(.{})).?.permit.binding;
                    const args = try std.fmt.allocPrint(arena, "{{\"action\":\"{d}\"}}", .{target});
                    try queueCallsForTesting(&database, &tmp, arena, second, "stop", "stop_action", &.{args});
                    const source_id = try storage.testing.queryU64(&database, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{second.operation_id});
                    const source: storage.ActionAttemptBinding = .{ .session = second.session, .action_id = source_id, .parent_operation_id = second.operation_id, .turn_id = second.turn_id };
                    const bash_busy: @import("execution.zig").DispatchCapacity = .{ .free_credit = .multiple, .mcp_open = true, .bash_open = false };
                    if (phase != .before_selection) {
                        const selected = (try database.nextCoreWork(bash_busy)).?.action;
                        try std.testing.expectEqual(source_id, selected.binding.action_id);
                    }
                    if (phase == .after_stop_selection) try std.testing.expect((try database.stopAction(source, target, .{})) == .selected);
                    switch (mode) {
                        .stop => {
                            var stop: protocol.SessionStopCommand = .{ .session = session };
                            try stop.key.set("stale-session-stop");
                            try std.testing.expect(database.stopSession(&stop, .{}) == .accepted);
                        },
                        .archive => {
                            var archive: protocol.SessionArchiveCommand = .{ .session = session };
                            try archive.key.set("stale-session-archive");
                            try std.testing.expect(database.archiveSession(&archive, .{}) == .accepted);
                        },
                    }
                    if (phase == .before_selection) {
                        if (try database.nextCoreWork(bash_busy)) |work| {
                            if (work == .action) try std.testing.expect(work.action.binding.action_id != source_id);
                        }
                    }
                    try std.testing.expectError(error.StaleActionAttemptBinding, database.stopAction(source, target, .{}));
                    if (phase == .after_stop_selection) {
                        try std.testing.expectEqual(@as(u64, 1), try storage.testing.queryU64(&database, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='cancelled'", .{target}));
                        try std.testing.expectEqual(@as(u64, 0), try storage.testing.queryU64(&database, "SELECT count(*) FROM admission WHERE source_action_id=?1", .{target}));
                    }
                    try std.testing.expect(!database.isFenced());
                    try configure.key.set("unrelated-still-works");
                    try std.testing.expect((try database.configure(&configure, .{})) == .accepted);
                }
            }
        }
    }.check);
}

pub const testing = if (@import("builtin").is_test) struct {
    const RunCoreAction = fn (*storage.Store, []const u8) anyerror!storage.CoreActionInput;

    pub fn checkOwnedActions(comptime runCoreAction: RunCoreAction) !void {
        try storage.testing.forEachEngine(struct {
            fn check(case: *storage.testing.Case) !void {
                for ([_]enum { running, restart, ended, waiting, queued }{ .running, .restart, .ended, .waiting, .queued }) |mode| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var database: storage.Store = undefined;
                    try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
                    defer database.close() catch unreachable;
                    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer arena_state.deinit();
                    const arena = arena_state.allocator();
                    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                    const workspace = try storage.testingCanonicalCwd(std.testing.io, &workspace_buffer);
                    var configure = try storage.testingCompleteConfiguration("stop-test", "", workspace, "model-a");
                    configure.configuration.tools = try .of(&.{ "bash", "stop_action" });
                    configure.configuration.permission_mode.state = .value;
                    try configure.configuration.permission_mode.value.set(if (mode == .waiting) "ask" else "bypass");
                    const session = (try database.configure(&configure, .{})).accepted.session;
                    try storage.testingSubmitMessage(&database, &tmp, "stop-task", "stop-task", session.slice(), "run");
                    const first = (try database.admitNextModelAttempt(.{})).?.permit.binding;
                    try queueCallsForTesting(&database, &tmp, arena, first, "target", "bash", &.{"{\"cmd\":\"true\",\"description\":\"Held\"}"});
                    const target = try storage.testing.queryU64(&database, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{first.operation_id});
                    var background: @import("command_input.zig").ActionBackgroundCommand = .{ .session = session, .action_id = target };
                    try background.key.set("stop-background");
                    try std.testing.expect(database.backgroundAction(.{ .command = &background }, .{}) == .accepted);
                    const effect = if (mode != .waiting and mode != .queued) (try database.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding else null;
                    if (mode == .ended) _ = try database.settleActionAttempt(effect.?, .succeeded, "finished before stop", .{});
                    const second = (try database.admitNextModelAttempt(.{})).?.permit.binding;
                    const args = try std.fmt.allocPrint(arena, "{{\"action\":\"{d}\"}}", .{target});
                    try queueCallsForTesting(&database, &tmp, arena, second, "stop", "stop_action", &.{args});
                    const bash_busy: @import("execution.zig").DispatchCapacity = .{ .free_credit = .multiple, .mcp_open = true, .bash_open = false };
                    if (mode == .waiting) {
                        try std.testing.expect(try database.nextCoreWork(bash_busy) == null);
                        var cancel: @import("command_input.zig").ActionStopCommand = .{ .session = session, .action_id = target };
                        try cancel.key.set("stop-waiting");
                        try std.testing.expect(database.requestActionStop(&cancel, .{}) == .accepted);
                    }
                    const stop = if (mode == .queued) blk: {
                        const selected = (try database.nextCoreWork(bash_busy)).?.action;
                        try std.testing.expect(try database.stopAction(selected.binding, target, .{}) == .selected);
                        break :blk selected;
                    } else try runCoreAction(&database, session.slice());
                    try std.testing.expect(stop.tool == .stop_action);
                    if (mode == .running) {
                        try std.testing.expect((try database.actionSupersededByStop(effect.?)) != null);
                        _ = try database.settleActionAttempt(effect.?, .succeeded, "late result", .{});
                    } else if (mode == .restart) {
                        try database.close();
                        try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
                        try storage.testing.recoverOnRestart(&database);
                    }
                    if (mode != .ended and mode != .waiting) {
                        const resumed = try runCoreAction(&database, session.slice());
                        try std.testing.expectEqual(stop.binding.action_id, resumed.binding.action_id);
                    }
                    const code = if (mode == .ended) "succeeded" else "cancelled";
                    const result = try arena.create(action_read.Read);
                    try database.readAction(&.{ .session = session, .action_id = stop.binding.action_id }, result);
                    try std.testing.expect(result.status == .resolved);
                    const reply = (try std.json.parseFromSliceLeaky(std.json.Value, arena, result.status.resolved.window.text.slice(), .{})).object;
                    try std.testing.expectEqualStrings(session.slice(), reply.get("session").?.string);
                    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{d}", .{target}), reply.get("action").?.string);
                    try std.testing.expectEqualStrings("resolved", reply.get("state").?.string);
                    const final = reply.get("final").?.object;
                    try std.testing.expectEqualStrings(code, final.get("code").?.string);
                    const expected = try arena.create(action_read.Read);
                    try database.readAction(&.{ .session = session, .action_id = target }, expected);
                    try std.testing.expect(expected.status == .resolved);
                    const text = final.get("window").?.object.get("text").?.string;
                    try std.testing.expectEqualStrings(expected.status.resolved.window.text.slice(), text);
                    if (mode == .ended) try std.testing.expectEqualStrings("finished before stop", text);
                    try std.testing.expectEqualStrings(try render(arena, expected), result.status.resolved.window.text.slice());
                    try std.testing.expectEqual(@as(u64, 1), try storage.testing.queryU64(&database, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code=?2", .{ target, code }));
                    if (mode != .ended) try std.testing.expectEqual(@as(u64, 0), try storage.testing.queryU64(&database, "SELECT count(*) FROM admission WHERE source_action_id=?1", .{target}));
                    try std.testing.expectEqual(@as(u64, 1), try storage.testing.queryU64(&database, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='succeeded'", .{stop.binding.action_id}));
                }
            }
        }.check);
    }

    pub fn checkForeignAction(comptime runCoreAction: RunCoreAction) !void {
        try storage.testing.forEachEngine(struct {
            fn check(case: *storage.testing.Case) !void {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var database: storage.Store = undefined;
                try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
                defer database.close() catch unreachable;
                var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try storage.testingCanonicalCwd(std.testing.io, &workspace_buffer);
                var configure = try storage.testingCompleteConfiguration("stop-owner", "", workspace, "model-a");
                configure.configuration.tools = try .of(&.{ "bash", "stop_action" });
                configure.configuration.permission_mode.state = .value;
                try configure.configuration.permission_mode.value.set("bypass");
                const owner = (try database.configure(&configure, .{})).accepted.session;
                try storage.testingSubmitMessage(&database, &tmp, "owner-input", "owner-input", owner.slice(), "run");
                const first = (try database.admitNextModelAttempt(.{})).?.permit.binding;
                try queueCallsForTesting(&database, &tmp, arena, first, "target", "bash", &.{"{\"cmd\":\"true\",\"description\":\"Held\"}"});
                const target = try storage.testing.queryU64(&database, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{first.operation_id});
                const effect = (try database.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
                try configure.key.set("stop-foreign");
                const foreign = (try database.configure(&configure, .{})).accepted.session;
                try storage.testingSubmitMessage(&database, &tmp, "foreign-input", "foreign-input", foreign.slice(), "stop");
                const second = (try database.admitModelAttempt(.message, .{})).?.permit.binding;
                const args = try std.fmt.allocPrint(arena, "{{\"action\":\"{d}\"}}", .{target});
                try queueCallsForTesting(&database, &tmp, arena, second, "foreign", "stop_action", &.{args});
                const stop = try runCoreAction(&database, foreign.slice());
                try std.testing.expect(stop.tool == .stop_action);
                const result = try arena.create(action_read.Read);
                try database.readAction(&.{ .session = foreign, .action_id = stop.binding.action_id }, result);
                try std.testing.expect(result.status == .resolved);
                try std.testing.expectEqualStrings("Rui could not stop the Action: action names no Action in your own Session.", result.status.resolved.window.text.slice());
                try std.testing.expectEqual(@as(u64, 1), try storage.testing.queryU64(&database, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='failed'", .{stop.binding.action_id}));
                try std.testing.expectEqual(@as(u64, 0), try storage.testing.queryU64(&database, "SELECT count(*) FROM action_stop WHERE target_action_id=?1", .{target}));
                try std.testing.expect((try database.actionSupersededByStop(effect)) == null);
            }
        }.check);
    }

    pub fn checkTypedResolution(comptime runCoreAction: RunCoreAction) !void {
        try storage.testing.forEachEngine(struct {
            fn check(case: *storage.testing.Case) !void {
                const png = @embedFile("codecs/fixtures/image-input/pixel.png");
                for ([_]bool{ false, true }) |reopen| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var database: storage.Store = undefined;
                    try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
                    var opened = true;
                    defer if (opened) database.close() catch unreachable;
                    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer arena_state.deinit();
                    const arena = arena_state.allocator();
                    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                    var configure = try storage.testingCompleteConfiguration("typed-control", "", try storage.testingCanonicalCwd(std.testing.io, &workspace_buffer), "model-a");
                    configure.configuration.tools = try .of(&.{ "read_image", "stop_action" });
                    const session = (try database.configure(&configure, .{})).accepted.session;
                    try storage.testingSubmitMessage(&database, &tmp, "typed-task", "typed-task", session.slice(), "inspect");
                    const first = (try database.admitNextModelAttempt(.{})).?.permit.binding;
                    try queueCallsForTesting(&database, &tmp, arena, first, "typed-target", "read_image", &.{"{\"path\":\"/image.png\"}"});
                    const selected = (try database.nextAction(.read_image, .fromFree(1, false))).?;
                    const effect = (try database.admitActionAttempt(selected, 1234, .{})).?.permit.binding;
                    try storage.testing.settleTestActionParts(&database, &tmp, effect, &.{
                        .{ .bytes = png, .kind = .{ .image = .{} } },
                    });
                    const content_id = try storage.testing.queryU64(&database, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{selected.action_id});
                    if (reopen) {
                        try database.close();
                        opened = false;
                        try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
                        opened = true;
                    }
                    const request: action_read.Request = .{ .session = session, .action_id = selected.action_id };
                    const original_position = try storage.testing.queryU64(&database, "SELECT acceptance_position FROM action_operation WHERE action_id=?1", .{selected.action_id});
                    const original_content = try storage.testingContentReference(&database, content_id);
                    const next = (try database.admitNextModelAttempt(.{})).?.permit.binding;
                    const args = try std.fmt.allocPrint(arena, "{{\"action\":\"{d}\"}}", .{selected.action_id});
                    try queueCallsForTesting(&database, &tmp, arena, next, "typed-reader", "stop_action", &.{args});
                    const input = try runCoreAction(&database, session.slice());
                    try std.testing.expect(input.tool == .stop_action);
                    try std.testing.expect(!database.isFenced());
                    var result: action_read.Read = undefined;
                    try database.readAction(&.{ .session = session, .action_id = input.binding.action_id }, &result);
                    try std.testing.expect(result.status == .resolved);
                    const text = result.status.resolved.window.text.slice();
                    var retained: action_read.Read = undefined;
                    try database.readAction(&request, &retained);
                    try std.testing.expect(retained.status == .resolved_without_window);
                    const resolution = retained.status.resolved_without_window;
                    try std.testing.expectEqualStrings("succeeded", resolution.code.slice());
                    try std.testing.expectEqual(original_position, resolution.position);
                    try std.testing.expectEqualDeep(original_content, resolution.content.value.parts.identity);
                    try std.testing.expectEqualStrings("succeeded", result.status.resolved.resolution.code.slice());
                    const json = try std.json.parseFromSlice(std.json.Value, arena, text, .{});
                    defer json.deinit();
                    const final = json.value.object.get("final").?.object;
                    try std.testing.expectEqualStrings("resolved", json.value.object.get("state").?.string);
                    try std.testing.expect(final.get("window").? == .null);
                    try std.testing.expectEqualStrings("parts", final.get("content").?.object.get("type").?.string);
                    try std.testing.expectEqualStrings("succeeded", final.get("code").?.string);
                    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{d}", .{resolution.position}), final.get("position").?.string);
                    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{d}", .{resolution.content.value.parts.identity.length}), final.get("content").?.object.get("bytes").?.string);
                    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(resolution.content.value.parts.identity.digest, .lower), final.get("content").?.object.get("sha256").?.string);
                    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{d}", .{selected.action_id}), final.get("content").?.object.get("owner").?.object.get("action").?.string);
                    try std.testing.expectEqual(content_id, try storage.testing.queryU64(&database, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{selected.action_id}));
                    try std.testing.expectEqual(@as(u64, 0), try storage.testing.queryU64(&database, "SELECT count(*) FROM action_stop WHERE target_action_id=?1", .{selected.action_id}));
                    try std.testing.expect(!database.isFenced());
                }
            }
        }.check);
    }
} else struct {};

test "client stop replays an existing compound Resolution after reopen" {
    try storage.testing.forEachEngine(struct {
        fn check(case: *storage.testing.Case) !void {
            const png = @embedFile("codecs/fixtures/image-input/pixel.png");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var database: storage.Store = undefined;
            try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) database.close() catch unreachable;
            var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var configure = try storage.testingCompleteConfiguration("compound-client-stop", "", try storage.testingCanonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            configure.configuration.tools = try .of(&.{"read_image"});
            const session = (try database.configure(&configure, .{})).accepted.session;
            try storage.testingSubmitMessage(&database, &tmp, "compound-task", "compound-task", session.slice(), "inspect");
            const first = (try database.admitNextModelAttempt(.{})).?.permit.binding;
            try queueCallsForTesting(&database, &tmp, arena, first, "compound-target", "read_image", &.{"{\"path\":\"/image.png\"}"});
            const selected = (try database.nextAction(.read_image, .fromFree(1, false))).?;
            const effect = (try database.admitActionAttempt(selected, 1234, .{})).?.permit.binding;
            try storage.testing.settleTestActionParts(&database, &tmp, effect, &.{
                .{ .bytes = png, .kind = .{ .image = .{} } },
            });
            const request: action_read.Request = .{ .session = session, .action_id = selected.action_id };
            var original: action_read.Read = undefined;
            try database.readAction(&request, &original);
            try std.testing.expect(original.status == .resolved_without_window);
            const resolution = original.status.resolved_without_window;
            try std.testing.expectEqualStrings("succeeded", resolution.code.slice());
            const content_id = try storage.testing.queryU64(&database, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{selected.action_id});
            var stop: @import("command_input.zig").ActionStopCommand = .{ .session = session, .action_id = selected.action_id };
            try stop.key.set("compound-stop");
            const result = database.requestActionStop(&stop, .{});
            try std.testing.expect(result == .accepted);
            try std.testing.expect(!result.accepted.replayed);
            try std.testing.expectEqual(selected.action_id, result.accepted.action_id);
            try std.testing.expectEqual(resolution.position, result.accepted.resolution.?);
            try std.testing.expect(!database.isFenced());
            try database.close();
            opened = false;
            try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
            opened = true;
            const replay = database.requestActionStop(&stop, .{});
            try std.testing.expect(replay == .accepted);
            try std.testing.expect(replay.accepted.replayed);
            try std.testing.expectEqual(result.accepted.action_id, replay.accepted.action_id);
            try std.testing.expectEqual(result.accepted.resolution, replay.accepted.resolution);
            var retained: action_read.Read = undefined;
            try database.readAction(&request, &retained);
            try std.testing.expect(retained.status == .resolved_without_window);
            try std.testing.expectEqual(resolution.position, retained.status.resolved_without_window.position);
            try std.testing.expectEqualStrings(resolution.code.slice(), retained.status.resolved_without_window.code.slice());
            try std.testing.expectEqualDeep(resolution.content, retained.status.resolved_without_window.content);
            try std.testing.expectEqualDeep(@import("content_value.zig").Owner{ .action = selected.action_id }, retained.status.resolved_without_window.content.value.parts.owner);
            try std.testing.expectEqual(content_id, try storage.testing.queryU64(&database, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{selected.action_id}));
            try std.testing.expectEqual(@as(u64, 0), try storage.testing.queryU64(&database, "SELECT count(*) FROM action_stop WHERE target_action_id=?1", .{selected.action_id}));
            try std.testing.expect(!database.isFenced());
        }
    }.check);
}

test "client Action stop shares selection, replay and final input suppression" {
    try storage.testing.forEachEngine(struct {
        fn check(case: *storage.testing.Case) !void {
            for ([_]enum { running, restart, ended, waiting }{ .running, .restart, .ended, .waiting }) |mode| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var database: storage.Store = undefined;
                try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
                defer database.close() catch unreachable;
                var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try storage.testingCanonicalCwd(std.testing.io, &workspace_buffer);
                var configure = try storage.testingCompleteConfiguration("client-stop", "", workspace, "model-a");
                configure.configuration.tools = try .of(&.{"bash"});
                configure.configuration.permission_mode.state = .value;
                try configure.configuration.permission_mode.value.set(if (mode == .waiting) "ask" else "bypass");
                const session = (try database.configure(&configure, .{})).accepted.session;
                try storage.testingSubmitMessage(&database, &tmp, "task", "task", session.slice(), "run");
                const first = (try database.admitNextModelAttempt(.{})).?.permit.binding;
                try queueCallsForTesting(&database, &tmp, arena, first, "target", "bash", &.{"{\"cmd\":\"true\",\"description\":\"Held\"}"});
                const target = try storage.testing.queryU64(&database, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{first.operation_id});
                var background: @import("command_input.zig").ActionBackgroundCommand = .{ .session = session, .action_id = target };
                try background.key.set("background");
                try std.testing.expect(database.backgroundAction(.{ .command = &background }, .{}) == .accepted);
                const effect = if (mode != .waiting) (try database.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding else null;
                if (mode == .ended) _ = try database.settleActionAttempt(effect.?, .succeeded, "finished before stop", .{});
                var stop: @import("command_input.zig").ActionStopCommand = .{ .session = session, .action_id = target };
                try stop.key.set("stop");
                const result = database.requestActionStop(&stop, .{});
                try std.testing.expect(result == .accepted);
                try std.testing.expect(!result.accepted.replayed);
                if (mode == .ended) {
                    try std.testing.expectEqual(try storage.testing.queryU64(&database, "SELECT acceptance_position FROM action_operation WHERE action_id=?1", .{target}), result.accepted.resolution.?);
                } else try std.testing.expect(result.accepted.resolution == null);
                if (mode == .running) {
                    try std.testing.expect((try database.actionSupersededByStop(effect.?)) != null);
                    _ = try database.settleActionAttempt(effect.?, .succeeded, "late result", .{});
                } else if (mode == .restart) {
                    try database.close();
                    try storage.testing.testingStore(case, &database, &tmp, std.testing.io);
                    try storage.testing.recoverOnRestart(&database);
                }
                const replay = database.requestActionStop(&stop, .{});
                try std.testing.expect(replay == .accepted and replay.accepted.replayed);
                try std.testing.expectEqual(result.accepted.resolution, replay.accepted.resolution);
                try std.testing.expectEqual(@as(u64, 1), try storage.testing.queryU64(&database, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code=?2", .{ target, if (mode == .ended) "succeeded" else "cancelled" }));
                if (mode != .ended) try std.testing.expectEqual(@as(u64, 0), try storage.testing.queryU64(&database, "SELECT count(*) FROM admission WHERE source_action_id=?1", .{target}));
                try stop.key.set("stop-after");
                const after = database.requestActionStop(&stop, .{});
                try std.testing.expectEqual(try storage.testing.queryU64(&database, "SELECT acceptance_position FROM action_operation WHERE action_id=?1", .{target}), after.accepted.resolution.?);
                stop.action_id = 0;
                try std.testing.expect(database.requestActionStop(&stop, .{}) == .conflict);
                try stop.key.set("invalid");
                try std.testing.expectEqual(@import("action_control.zig").Rejection.invalid_target, database.requestActionStop(&stop, .{}).rejected.code);
                stop.action_id = std.math.maxInt(i64);
                try stop.key.set("unknown");
                try std.testing.expectEqual(@import("action_control.zig").Rejection.unknown_action, database.requestActionStop(&stop, .{}).rejected.code);
                try configure.key.set("foreign");
                stop.session = (try database.configure(&configure, .{})).accepted.session;
                stop.action_id = target;
                try stop.key.set("foreign-stop");
                const foreign = database.requestActionStop(&stop, .{});
                try std.testing.expect(foreign == .rejected);
                try std.testing.expectEqual(@import("action_control.zig").Rejection.target_mismatch, foreign.rejected.code);
                try std.testing.expect(database.requestActionStop(&stop, .{}).rejected.replayed);
            }
        }
    }.check);
}
