const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const configuration_domain = @import("../domain/configuration.zig");
const model_facts_domain = @import("../domain/model_facts.zig");
const model_catalog = @import("../../model_catalog.zig");
const transition = @import("../transition.zig");
const store_testing = @import("../testing.zig");
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const TestingAsk = shared_fixtures.TestingAsk;
const TestingScript = shared_fixtures.TestingScript;
const completeSessionStop = shared_fixtures.completeSessionStop;
const testingBytesContent = shared_fixtures.testingBytesContent;

test "Store allocates six character IDs atomically retries collisions and replays creation" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            const Entropy = struct {
                var draws: usize = 0;
                fn random(_: ?*anyopaque, bytes: []u8) std.Io.RandomSecureError!void {
                    std.debug.assert(bytes.len == protocol.session_id_bytes);
                    @memset(bytes, if (draws < 2) 0 else 255);
                    draws += 1;
                }
            };
            Entropy.draws = 0;
            var vtable = std.testing.io.vtable.*;
            vtable.randomSecure = Entropy.random;
            var io = std.testing.io;
            io.vtable = &vtable;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(io, &workspace_buffer);
            var first = try completeConfiguration("first-creation", "", workspace, "model-a");
            const first_reply = try storage.configure(&first, .{});
            try std.testing.expect(first_reply == .accepted);
            const a = first_reply.accepted;
            try std.testing.expect(a.created and !a.replayed);
            try std.testing.expectEqualStrings("000000", a.session.slice());
            var second = try completeConfiguration("second-creation", "", workspace, "model-b");
            second.configuration.tools = try .of(&.{ "bash", "find_tools", "web_search" });
            second.configuration.loaded_tools = try .of(&.{ "bash", "find_tools" });
            var fresh_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
            const second_reply = try storage.configureInto(&second, &fresh_receipt, .{});
            try std.testing.expect(second_reply == .accepted);
            const b = second_reply.accepted;
            try std.testing.expect(b.created and !b.replayed);
            try std.testing.expectEqualStrings("zzzzzz", b.session.slice());
            try std.testing.expectEqual(@as(usize, 3), Entropy.draws);
            try std.testing.expectEqualStrings("model-a", (try store_core.readSessionForTesting(&storage, a.session.slice())).?.model.slice());
            try std.testing.expectEqualStrings("model-b", (try store_core.readSessionForTesting(&storage, b.session.slice())).?.model.slice());
            try std.testing.expect(b.configuration == &fresh_receipt);
            try std.testing.expectEqualStrings("bash,find_tools,web_search", fresh_receipt.tools.slice());
            try std.testing.expectEqualStrings("bash,find_tools", fresh_receipt.loaded_tools.slice());
            var replay_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
            const replay = (try storage.configureInto(&second, &replay_receipt, .{})).accepted;
            try std.testing.expect(replay.configuration == &replay_receipt);
            try std.testing.expectEqualStrings(fresh_receipt.connection.slice(), replay_receipt.connection.slice());
            try std.testing.expectEqualStrings(fresh_receipt.model.slice(), replay_receipt.model.slice());
            try std.testing.expectEqual(fresh_receipt.reasoning_effort, replay_receipt.reasoning_effort);
            try std.testing.expectEqualStrings(fresh_receipt.workspace.slice(), replay_receipt.workspace.slice());
            try std.testing.expectEqualStrings(fresh_receipt.tools.slice(), replay_receipt.tools.slice());
            try std.testing.expectEqualStrings(fresh_receipt.loaded_tools.slice(), replay_receipt.loaded_tools.slice());
            try std.testing.expectEqual(fresh_receipt.permission_mode, replay_receipt.permission_mode);
            try std.testing.expectEqual(fresh_receipt.compaction_trigger, replay_receipt.compaction_trigger);
            try std.testing.expect(replay.replayed and replay.created);
            try std.testing.expectEqualStrings(b.session.slice(), replay.session.slice());
            try std.testing.expectEqual(@as(usize, 3), Entropy.draws);
            const current = (try store_core.readSessionForTesting(&storage, a.session.slice())).?;
            try insertSessionForTesting(&storage, &current, "k7m2qz");
            for ([_]*const [protocol.session_id_bytes]u8{ "K7m2qx", "k7m2qi", "k7m\x00qx" }) |invalid| {
                try std.testing.expectError(error.StatementFailed, insertSessionForTesting(&storage, &current, invalid));
            }
            var unknown = try completeConfiguration("unknown-update", "k7m2qx", workspace, "model-c");
            try std.testing.expectEqual(protocol.ConfigurationRejection.unknown_session, (try storage.configure(&unknown, .{})).rejected.code);
            try std.testing.expect(try store_core.readSessionForTesting(&storage, "k7m2qx") == null);
            for ([_][]const u8{"old/name"}, 0..) |invalid, index| {
                var key: [32]u8 = undefined;
                var bad = try completeConfiguration(try std.fmt.bufPrint(&key, "invalid-id-{d}", .{index}), invalid, workspace, "model-c");
                try std.testing.expectEqual(protocol.ConfigurationRejection.invalid_session_reference, (try storage.configure(&bad, .{})).rejected.code);
            }
            try std.testing.expectEqual(@as(usize, 3), Entropy.draws);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "Store distinguishes noncanonical Session references from canonical unknown messages and controls" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const content = try testingBytesContent(&tmp, "reference-input", "input\x00with\nbytes");
            defer content.file.?.close(std.testing.io);
            const references = [_][]const u8{ "", "short", "1234567", "K7m2qx", "k7m2qi", "k7\x00qx", "old/name", "k7m2qx" };
            for (references, 0..) |reference, index| {
                const canonical_unknown = index == references.len - 1;
                var key: [64]u8 = undefined;
                var message: wire_request.MessageCommand = .{ .text = content };
                try message.key.set(try std.fmt.bufPrint(&key, "reference-message-{d}", .{index}));
                try message.session.set(reference);
                const message_reply = storage.submitMessageWithModel(&message, null, .{});
                try std.testing.expect(message_reply == .rejected);
                try std.testing.expectEqual(if (canonical_unknown) protocol.MessageRejection.unknown_session else .invalid_session_reference, message_reply.rejected.code);
                const message_replay = storage.submitMessageWithModel(&message, null, .{});
                try std.testing.expect(message_replay == .rejected and message_replay.rejected.replayed);
                try std.testing.expectEqual(message_reply.rejected.code, message_replay.rejected.code);

                var stop = try completeSessionStop(try std.fmt.bufPrint(&key, "reference-stop-{d}", .{index}), reference);
                const stop_reply = storage.stopSession(&stop, .{});
                try std.testing.expect(stop_reply == .rejected);
                try std.testing.expectEqual(if (canonical_unknown) protocol.SessionStopRejection.unknown_session else .invalid_session_reference, stop_reply.rejected.code);
                const stop_replay = storage.stopSession(&stop, .{});
                try std.testing.expect(stop_replay == .rejected and stop_replay.rejected.replayed);
                try std.testing.expectEqual(stop_reply.rejected.code, stop_replay.rejected.code);

                var interrupt: protocol.ModelInterruptionCommand = .{ .turn_id = 1, .operation_id = 1 };
                try interrupt.key.set(try std.fmt.bufPrint(&key, "reference-interrupt-{d}", .{index}));
                try interrupt.session.set(reference);
                const interrupt_reply = storage.interruptModel(&interrupt, .{});
                try std.testing.expect(interrupt_reply == .rejected);
                try std.testing.expectEqual(if (canonical_unknown) protocol.ModelInterruptionRejection.unknown_session else .invalid_session_reference, interrupt_reply.rejected.code);
                const interrupt_replay = storage.interruptModel(&interrupt, .{});
                try std.testing.expect(interrupt_replay == .rejected and interrupt_replay.rejected.replayed);
                try std.testing.expectEqual(interrupt_reply.rejected.code, interrupt_replay.rejected.code);

                var permission: protocol.PermissionDecisionCommand = .{ .action_id = 1 };
                try permission.key.set(try std.fmt.bufPrint(&key, "reference-permission-{d}", .{index}));
                try permission.session.set(reference);
                const permission_reply = storage.decidePermission(&permission, .{});
                try std.testing.expect(permission_reply == .rejected);
                try std.testing.expectEqual(if (canonical_unknown) protocol.PermissionDecisionRejection.unknown_session else .invalid_session_reference, permission_reply.rejected.code);
                const permission_replay = storage.decidePermission(&permission, .{});
                try std.testing.expect(permission_replay == .rejected and permission_replay.rejected.replayed);
                try std.testing.expectEqual(permission_reply.rejected.code, permission_replay.rejected.code);
                try std.testing.expect(!storage.isFenced());
            }
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE content_id NOT IN (SELECT description_content_id FROM tool_record) AND content_id NOT IN (SELECT input_schema_content_id FROM tool_record)", .{}));
            try std.testing.expectEqual(@as(u64, references.len), try store_testing.queryU64(&storage, "SELECT count(*) FROM command cmd JOIN content c ON c.content_id=cmd.primary_content_id WHERE cmd.kind=2 AND cmd.accepted=0 AND cmd.secondary_content_id IS NULL AND c.form=0 AND c.byte_length=?1 AND c.digest=?2", .{ content.length, store_testing.Blob{ .bytes = &content.digest } }));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission", .{}));
        }
    }.run);
}

const SessionInsert = struct {
    pub const Guards = error{};
    current: *const configuration_domain.CurrentConfiguration,
    ref: *const [protocol.session_id_bytes]u8,
    then: TestingAsk,
    publication: configuration_domain.Publication = undefined,

    pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
        if (ran == 0) {
            try b.publication.allocate(r, 1);
            return .round;
        }
        if (ran != 1) return b.then;
        const creation: configuration_domain.Creation = .{
            .birth = .{ .ref = b.ref.*, .seq = try r.identity(.birth_id) },
            .workspace_key = b.current.workspace_key,
            .workspace_digest = store_core.workspaceDigest(b.current.workspace.slice()),
            .settings = b.current,
            .parent = null,
            .creator = null,
            .lane = null,
            .offer = .{},
            .compaction_choice = null,
            .catalog = null,
            .supplied_instructions = false,
        };
        _ = try creation.install(r, try b.publication.at(0));
        return .round;
    }
};

fn insertSessionForTesting(storage: *Store, current: *const configuration_domain.CurrentConfiguration, ref: *const [protocol.session_id_bytes]u8) !void {
    const entry = try store_core.enter(storage.testingLane(), .none);
    defer entry.release();
    var insert: SessionInsert = .{ .current = current, .ref = ref, .then = .done };
    return TestingScript(SessionInsert).run(&entry, &insert);
}

fn writeSessionForTesting(storage: *Store, current: *const configuration_domain.CurrentConfiguration, ref: *const [protocol.session_id_bytes]u8, then: TestingAsk) !void {
    const entry = try store_core.enter(storage.testingLane(), .none);
    defer entry.release();
    var insert: SessionInsert = .{ .current = current, .ref = ref, .then = then };
    return entry.finish(store_core.Ordinary.none, TestingScript(SessionInsert).run(&entry, &insert));
}

test "existing Store rejects a different canonical identity" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try storage.close();
            var refused: Store = undefined;
            try std.testing.expectError(
                if (case.engine == .sqlite) error.StoreIdentityMismatch else error.WrongStoreIdentity,
                store_testing.testingStoreWith(case, &refused, &tmp, std.testing.io, .{ .identity = "/different/canonical/store" }),
            );
        }
    }.run);
}

test "opening derives again a stored head that is neither idle nor decodable" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            const session = try store_testing.configureTestSession(&storage, "damaged-head");
            const idle = @import("../../session_state.zig").detail.idle_text;
            for ([_][]const u8{ "{\"v\":3}", "{\"v\":1,\"extra\":1}", idle }) |stored| {
                try store_testing.writeHeadForTesting(&storage, session.slice(), stored);
                try @import("../opening.zig").deriveHeads(&storage);
                try std.testing.expectEqualSlices(u8, idle, (try store_testing.headForTesting(&storage, arena_state.allocator(), session.slice())).?);
            }
        }
    }.run);
}

test "opening derives every damaged head once, across empty, full and partial pages" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]usize{ 0, 4, 5, 12 }) |damaged_count| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena_state.deinit();
                const idle = @import("../../session_state.zig").detail.idle_text;
                var sessions: [12]@TypeOf(try store_testing.configureTestSession(&storage, "open-head-0")) = undefined;
                for (sessions[0..damaged_count], 0..) |*session, i| {
                    var name: [16]u8 = undefined;
                    session.* = try store_testing.configureTestSession(&storage, try std.fmt.bufPrint(&name, "open-head-{d}", .{i}));
                    try store_testing.writeHeadForTesting(&storage, session.slice(), "{\"v\":3}");
                }
                for (0..2) |_| {
                    try @import("../opening.zig").deriveHeads(&storage);
                    try std.testing.expect(!storage.isFenced());
                    for (sessions[0..damaged_count]) |*session|
                        try std.testing.expectEqualSlices(u8, idle, (try store_testing.headForTesting(&storage, arena_state.allocator(), session.slice())).?);
                }
            }
        }
    }.run);
}

fn repairHomes(case: *store_testing.Case) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
    const count: u8 = @intCast(storage.lanes().len);
    const idle = @import("../../session_state.zig").detail.idle_text;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var damaged: [store_core.compiled_lanes]protocol.Bounded(protocol.max_session_bytes) = undefined;
    var intact: [store_core.compiled_lanes]protocol.Bounded(protocol.max_session_bytes) = undefined;
    for (0..count) |home| {
        var damaged_prefix: [24]u8 = undefined;
        var intact_prefix: [24]u8 = undefined;
        damaged[home] = try store_testing.configureTestSessionHomedOn(&storage, @intCast(home), count, try std.fmt.bufPrint(&damaged_prefix, "repair-a-{d}", .{home}));
        intact[home] = try store_testing.configureTestSessionHomedOn(&storage, @intCast(home), count, try std.fmt.bufPrint(&intact_prefix, "repair-b-{d}", .{home}));
        try store_testing.writeHeadForTesting(&storage, damaged[home].slice(), "{\"v\":3}");
    }
    try storage.close();
    for (0..2) |_| {
        try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
        try std.testing.expect(!storage.isFenced());
        for (0..count) |home| {
            try std.testing.expectEqualSlices(u8, idle, (try store_testing.headForTesting(&storage, arena, damaged[home].slice())).?);
            try std.testing.expectEqualSlices(u8, idle, (try store_testing.headForTesting(&storage, arena, intact[home].slice())).?);
        }
        try storage.close();
    }
}

test "L1 T07b opening repairs damaged heads on every home lane once and a second open is stable" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            try repairHomes(case);
        }
    }.run);
}

test "a Lane fences rather than write a Session homed on another lane, and saves nothing for it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try store_testing.configureTestSession(&storage, "slice-owner");
            const current = (try store_core.readSessionForTesting(&storage, session.slice())).?;
            const lane = storage.testingLane();
            lane.count = 2;
            defer lane.count = 1;
            try writeSessionForTesting(&storage, &current, "k7m2qy", .commit);
            try std.testing.expectError(error.SessionOutsideLane, writeSessionForTesting(&storage, &current, "k7m2qz", .commit));
            try std.testing.expect(storage.isFenced());
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const rows = try store_testing.tableRows(&storage, arena.allocator(), "session");
            const column = for (rows.names, 0..) |name, index| {
                if (std.mem.eql(u8, name, "session_ref")) break index;
            } else return error.TestUnexpectedResult;
            var saved: [2]bool = @splat(false);
            for (rows.rows) |row| for ([_][]const u8{ "k7m2qy", "k7m2qz" }, &saved) |ref, *seen| {
                if (std.mem.eql(u8, row[column].?, ref)) seen.* = true;
            };
            try std.testing.expectEqual([2]bool{ true, false }, saved);
        }
    }.run);
}

test "L1 a Host-wide write on a lane other than lane 0 fences the Host and saves nothing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (storage.lanes().len < 2) return;
            const entries = [_]model_catalog.Entry{.{ .id = "host-wide-lane", .context_window = 1, .efforts = .{}, .provider = "openai" }};
            const save = struct {
                fn run(lane: *store_core.Lane, saved: []const model_catalog.Entry) !void {
                    return transition.apply(lane, model_facts_domain.Save, .{ .entries = saved, .etag = @as(?[]const u8, "\"lane\"") }, .{});
                }
            }.run;
            try std.testing.expectError(error.HostOutsideLane, storage.queue().write(save, &storage.lanes()[1], .{entries[0..]}));
            try std.testing.expect(storage.isFenced());
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const rows = try store_testing.tableRows(&storage, arena.allocator(), "provider_model_fact");
            try std.testing.expectEqual(@as(usize, 0), rows.rows.len);
        }
    }.run);
}
