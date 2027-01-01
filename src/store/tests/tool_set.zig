const opening = @import("../opening.zig");
const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const tool_defs = @import("../../tools.zig");
const tool_record = @import("../../tool_record.zig");
const command_input = @import("../../command_input.zig");
const tool_offer_domain = @import("../domain/tool_offer.zig");
const tool_set_domain = @import("../domain/tool_set.zig");
const store_core = @import("../Store.zig");
const app_tools = @import("../../tool_record.zig").app_tools;
const Store = store_core.Store;
const command_domain = @import("../domain/command.zig");
const historical_domain = @import("../domain/historical.zig");
const store_testing = @import("../testing.zig");
const unit_calls = @import("../testing_live.zig");
const rsql = @import("../rsql.zig");
const change_ring = @import("../../change_ring.zig");
const store_slice = @import("../../store_slice.zig");
const TestingReader = store_testing.TestingReader;
const TestingPage = store_testing.TestingPage;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCall = shared_fixtures.TestingCall;
const expectToolSetNames = shared_fixtures.expectToolSetNames;
const membershipToolSet = shared_fixtures.membershipToolSet;
const membership_records = shared_fixtures.membership_records;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const AttemptBinding = store_core.AttemptBinding;
const testingAgentSpec = shared_fixtures.testingAgentSpec;
const testingHostToolRecords = shared_fixtures.testingHostToolRecords;

test "loaded tools configure defaults equality membership and reachability, and every tool set's detail lists its members by owner" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);

            var initial = try completeConfiguration("loaded-default", "", workspace, "model-a");
            const created = try storage.configure(&initial, .{});
            try std.testing.expect(created == .accepted);
            const session = created.accepted.session;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT count(*) FROM head_settings session WHERE session_ref=?1 AND loaded_tool_set_id IS NULL", .{session.slice()}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1 AND loaded_tool_set_id IS NULL", .{session.slice()}));

            var update: wire_request.ConfigureCommand = .{};
            try update.session.set(session.slice());
            try update.key.set("loaded-equal");
            update.configuration.tools = try .of(&.{"bash"});
            update.configuration.loaded_tools = try .of(&.{"bash"});
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try std.testing.expect((try storage.configure(&update, .{})).accepted.replayed);
            var conflict = update;
            conflict.configuration.loaded_tools.state = .omitted;
            try std.testing.expect(try storage.configure(&conflict, .{}) == .conflict);

            try update.key.set("loaded-not-in-tools");
            update.configuration.loaded_tools = try .of(&.{"web_search"});
            const outside = try storage.configure(&update, .{});
            try std.testing.expect(outside == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.loaded_tools_not_in_tools, outside.rejected.code);
            try std.testing.expect((try storage.configure(&update, .{})).rejected.replayed);

            try update.key.set("loaded-unreachable");
            update.configuration.loaded_tools = try .of(&.{});
            const unreachable_set = try storage.configure(&update, .{});
            try std.testing.expect(unreachable_set == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.loaded_tools_unreachable, unreachable_set.rejected.code);

            try update.key.set("loaded-saved-tools");
            update.configuration.tools.state = .omitted;
            update.configuration.loaded_tools = try .of(&.{"web_search"});
            const saved_outside = try storage.configure(&update, .{});
            try std.testing.expect(saved_outside == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.loaded_tools_not_in_tools, saved_outside.rejected.code);

            try update.key.set("loaded-follow-tools");
            update.configuration.tools = try .of(&.{ "bash", "web_search" });
            update.configuration.loaded_tools.state = .omitted;
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1 AND loaded_tool_set_id IS NULL", .{session.slice()}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT count(*) FROM head_settings session WHERE session_ref=?1 AND loaded_tool_set_id IS NULL AND revision=3", .{session.slice()}));

            var equal = try completeConfiguration("loaded-create-equal", "", workspace, "model-a");
            equal.configuration.tools = try .of(&.{"bash"});
            equal.configuration.loaded_tools = try .of(&.{"bash"});
            try std.testing.expect(try storage.configure(&equal, .{}) == .accepted);
            try equal.key.set("loaded-create-empty");
            equal.configuration.tools = try .of(&.{});
            equal.configuration.loaded_tools = try .of(&.{});
            try std.testing.expect(try storage.configure(&equal, .{}) == .accepted);
            try equal.key.set("loaded-create-unreachable");
            equal.configuration.tools = try .of(&.{"bash"});
            const rejected_create = try storage.configure(&equal, .{});
            try std.testing.expect(rejected_create == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.loaded_tools_unreachable, rejected_create.rejected.code);
            try expectDetailsMatchMembers(&storage);
        }
    }.run);
}

const detail_mismatches = "SELECT count(*) FROM tool_set t WHERE t.detail IS NULL OR @distinct(@json(t.detail),@json(" ++ tool_set_domain.detailSql("t.tool_set_id") ++ "))";

fn expectDetailsMatchMembers(storage: *Store) !void {
    try std.testing.expect(try store_testing.queryU64(storage, "SELECT count(*) FROM tool_set", .{}) >= 3);
    const mismatches = switch (storage.kind()) {
        .sqlite => try store_testing.sqliteQueryU64(storage.sqliteDatabase(), comptime std.fmt.comptimePrint("{s}", .{rsql.render(.sqlite, detail_mismatches)}), .{}),
        .mysql => try store_testing.queryU64(storage, detail_mismatches, .{}),
    };
    try std.testing.expectEqual(@as(u64, 0), mismatches);
}

test "loaded tools preserve and intersect a saved subset through the tool set" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var initial = try completeConfiguration("loaded-subset-create", "", workspace, "model-a");
            initial.configuration.tools = try .of(&.{ "bash", "find_tools", "web_search" });
            initial.configuration.loaded_tools = try .of(&.{ "bash", "find_tools" });
            const created = try storage.configure(&initial, .{});
            try std.testing.expect(created == .accepted);
            const session = created.accepted.session;
            const loaded_id = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT loaded_tool_set_id FROM head_settings session WHERE session_ref=?1", .{session.slice()});
            try std.testing.expect(loaded_id > 0);

            var update: wire_request.ConfigureCommand = .{};
            try update.session.set(session.slice());
            try update.key.set("loaded-subset-label");
            update.configuration.label.state = .value;
            try update.configuration.label.value.set("same loaded subset");
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try std.testing.expectEqual(loaded_id, try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT loaded_tool_set_id FROM head_settings session WHERE session_ref=?1", .{session.slice()}));

            try update.key.set("loaded-subset-intersect");
            update.configuration.tools = try .of(&.{ "find_tools", "web_search" });
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT count(*) FROM head_settings s JOIN tool_set_member m ON m.tool_set_id=s.loaded_tool_set_id " ++
                "JOIN tool_record t ON t.tool_record_id=m.tool_record_id WHERE s.session_ref=?1 AND t.name='find_tools'", .{session.slice()}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT member_count FROM head_settings s JOIN tool_set t ON t.tool_set_id=s.loaded_tool_set_id WHERE s.session_ref=?1", .{session.slice()}));

            try update.key.set("loaded-subset-grow-tools");
            update.configuration.tools = try .of(&.{ "bash", "find_tools", "web_search" });
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT member_count FROM head_settings s JOIN tool_set t ON t.tool_set_id=s.loaded_tool_set_id WHERE s.session_ref=?1", .{session.slice()}));

            try update.key.set("loaded-subset-fallback");
            update.configuration.tools = try .of(&.{"bash"});
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT count(*) FROM head_settings session WHERE session_ref=?1 AND loaded_tool_set_id IS NULL", .{session.slice()}));

            try update.key.set("loaded-subset-clear");
            update.configuration.tools = try .of(&.{});
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT count(*) FROM head_settings session WHERE session_ref=?1 AND loaded_tool_set_id IS NULL", .{session.slice()}));

            try update.key.set("loaded-subset-equal");
            update.configuration.tools = try .of(&.{ "bash", "find_tools", "web_search" });
            update.configuration.loaded_tools = try .of(&.{ "bash", "find_tools", "web_search" });
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT count(*) FROM head_settings session WHERE session_ref=?1 AND loaded_tool_set_id IS NULL", .{session.slice()}));
            const source = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT tool_set_id FROM head_settings session WHERE session_ref=?1", .{session.slice()});
            try store_testing.exec(&storage, "UPDATE tool_set_member SET ordinal=3 WHERE tool_set_id=?1 AND ordinal=0", .{source});
            try store_testing.exec(&storage, "UPDATE tool_set_member SET ordinal=0 WHERE tool_set_id=?1 AND ordinal=2", .{source});
            try store_testing.exec(&storage, "UPDATE tool_set_member SET ordinal=2 WHERE tool_set_id=?1 AND ordinal=3", .{source});
            try update.key.set("loaded-reversed-source");
            update.configuration.tools.state = .omitted;
            update.configuration.loaded_tools = try .of(&.{ "bash", "find_tools" });
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try std.testing.expectEqual(loaded_id, try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT loaded_tool_set_id FROM head_settings session WHERE session_ref=?1", .{session.slice()}));
            try std.testing.expect((try storage.configure(&update, .{})).accepted.replayed);

            try update.key.set("loaded-subset-empty");
            update.configuration.tools = try .of(&.{});
            update.configuration.loaded_tools.state = .omitted;
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT count(*) FROM head_settings session WHERE session_ref=?1 AND loaded_tool_set_id IS NULL", .{session.slice()}));
        }
    }.run);
}

const loaded_tool_selections = [_][]const []const u8{
    &.{},
    &.{"bash"},
    &.{"find_tools"},
    &.{ "bash", "find_tools" },
    &.{"web_search"},
    &.{ "bash", "web_search" },
    &.{ "find_tools", "web_search" },
    &.{ "bash", "find_tools", "web_search" },
};

fn expectLoadedRevision(storage: *Store, session: []const u8, revision: u64, tools: []const []const u8, loaded: []const []const u8) !void {
    const saved_tools = try store_testing.queryU64(storage, "SELECT tool_set_id FROM session_revision WHERE session_ref=?1 AND revision=?2", .{ session, revision });
    const saved_loaded = try store_testing.queryU64(storage, "SELECT coalesce(loaded_tool_set_id,tool_set_id) FROM session_revision WHERE session_ref=?1 AND revision=?2", .{ session, revision });
    try expectToolSetNames(storage, saved_tools, tools);
    try expectToolSetNames(storage, saved_loaded, loaded);
    try std.testing.expectEqual(@as(u64, @intFromBool(tools.len == loaded.len)), try store_testing.queryU64(storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1 AND revision=?2 AND loaded_tool_set_id IS NULL", .{ session, revision }));
}

fn expectCurrentLoadedRevision(storage: *Store, session: []const u8, revision: u64) !void {
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) FROM session s JOIN session_revision r ON r.session_ref=s.session_ref AND r.revision=s.revision WHERE s.session_ref=?1 AND s.revision=?2", .{ session, revision }));
}

test "loaded tools configure implicit changes cover every three-tool intent and replacement" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const Prior = struct { tools: usize, loaded: usize, expected: [8]usize };
            const prior_intents = [_]Prior{
                .{ .tools = 0, .loaded = 0, .expected = .{ 0, 1, 2, 3, 4, 5, 6, 7 } },
                .{ .tools = 1, .loaded = 1, .expected = .{ 0, 1, 2, 3, 4, 5, 6, 7 } },
                .{ .tools = 2, .loaded = 2, .expected = .{ 0, 1, 2, 3, 4, 5, 6, 7 } },
                .{ .tools = 3, .loaded = 3, .expected = .{ 0, 1, 2, 3, 4, 5, 6, 7 } },
                .{ .tools = 4, .loaded = 4, .expected = .{ 0, 1, 2, 3, 4, 5, 6, 7 } },
                .{ .tools = 5, .loaded = 5, .expected = .{ 0, 1, 2, 3, 4, 5, 6, 7 } },
                .{ .tools = 6, .loaded = 6, .expected = .{ 0, 1, 2, 3, 4, 5, 6, 7 } },
                .{ .tools = 7, .loaded = 7, .expected = .{ 0, 1, 2, 3, 4, 5, 6, 7 } },
                .{ .tools = 3, .loaded = 2, .expected = .{ 0, 1, 2, 2, 4, 5, 2, 2 } },
                .{ .tools = 6, .loaded = 2, .expected = .{ 0, 1, 2, 2, 4, 5, 2, 2 } },
                .{ .tools = 7, .loaded = 2, .expected = .{ 0, 1, 2, 2, 4, 5, 2, 2 } },
                .{ .tools = 7, .loaded = 3, .expected = .{ 0, 1, 2, 3, 4, 5, 2, 3 } },
                .{ .tools = 7, .loaded = 6, .expected = .{ 0, 1, 2, 2, 4, 5, 6, 6 } },
            };
            for (prior_intents, 0..) |prior, prior_index| for (loaded_tool_selections, 0..) |next_tools, next_index| {
                var key_buffer: [64]u8 = undefined;
                var initial = try completeConfiguration(try std.fmt.bufPrint(&key_buffer, "implicit-create-{d}-{d}", .{ prior_index, next_index }), "", workspace, "model-a");
                initial.configuration.tools = try .of(loaded_tool_selections[prior.tools]);
                initial.configuration.loaded_tools = try .of(loaded_tool_selections[prior.loaded]);
                const created = try storage.configure(&initial, .{});
                try std.testing.expect(created == .accepted);
                const session = created.accepted.session.slice();

                var update: wire_request.ConfigureCommand = .{};
                try update.key.set(try std.fmt.bufPrint(&key_buffer, "implicit-update-{d}-{d}", .{ prior_index, next_index }));
                try update.session.set(session);
                update.configuration.tools = try .of(next_tools);
                const changed = try storage.configure(&update, .{});
                try std.testing.expect(changed == .accepted);
                try std.testing.expectEqual(@as(u64, 2), changed.accepted.revision);
                try expectLoadedRevision(&storage, session, 2, next_tools, loaded_tool_selections[prior.expected[next_index]]);
                try expectCurrentLoadedRevision(&storage, session, 2);
                try expectLoadedRevision(&storage, session, 1, loaded_tool_selections[prior.tools], loaded_tool_selections[prior.loaded]);
                try std.testing.expect((try storage.configure(&update, .{})).accepted.replayed);
                try expectCurrentLoadedRevision(&storage, session, 2);
            };
        }
    }.run);
}

test "loaded tools configure explicit selections retain membership and reachability refusals" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const Outcome = enum { accepted, outside, unreachable_set };
            const a = Outcome.accepted;
            const o = Outcome.outside;
            const u = Outcome.unreachable_set;
            const outcomes = [8][8]Outcome{
                .{ a, o, o, o, o, o, o, o },
                .{ u, a, o, o, o, o, o, o },
                .{ u, o, a, o, o, o, o, o },
                .{ u, u, a, a, o, o, o, o },
                .{ u, o, o, o, a, o, o, o },
                .{ u, u, o, o, u, a, o, o },
                .{ u, o, a, o, u, o, a, o },
                .{ u, u, a, a, u, u, a, a },
            };
            for ([_]bool{ false, true }) |explicit_tools| for (loaded_tool_selections, 0..) |tools, tools_index| for (loaded_tool_selections, 0..) |loaded, loaded_index| {
                var key_buffer: [64]u8 = undefined;
                var initial = try completeConfiguration(try std.fmt.bufPrint(&key_buffer, "explicit-create-{}-{d}-{d}", .{ explicit_tools, tools_index, loaded_index }), "", workspace, "model-a");
                initial.configuration.tools = try .of(tools);
                const created = try storage.configure(&initial, .{});
                try std.testing.expect(created == .accepted);
                const session = created.accepted.session.slice();
                var update: wire_request.ConfigureCommand = .{};
                try update.key.set(try std.fmt.bufPrint(&key_buffer, "explicit-update-{}-{d}-{d}", .{ explicit_tools, tools_index, loaded_index }));
                try update.session.set(session);
                if (explicit_tools) update.configuration.tools = try .of(tools);
                update.configuration.loaded_tools = try .of(loaded);
                const result = try storage.configure(&update, .{});
                const outcome = outcomes[tools_index][loaded_index];
                switch (outcome) {
                    .accepted => {
                        try std.testing.expect(result == .accepted);
                        try expectLoadedRevision(&storage, session, 2, tools, loaded);
                        try expectCurrentLoadedRevision(&storage, session, 2);
                    },
                    .outside, .unreachable_set => {
                        try std.testing.expect(result == .rejected);
                        try std.testing.expectEqual(if (outcome == .outside) protocol.ConfigurationRejection.loaded_tools_not_in_tools else protocol.ConfigurationRejection.loaded_tools_unreachable, result.rejected.code);
                        try std.testing.expect((try storage.configure(&update, .{})).rejected.replayed);
                        try expectCurrentLoadedRevision(&storage, session, 1);
                        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1", .{session}));
                    },
                }
                try expectLoadedRevision(&storage, session, 1, tools, tools);
            };
        }
    }.run);
}

test "loaded tools configure fallback changes saved and resumed Sessions only with explicit tools" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const original_tools = loaded_tool_selections[7];
            const original_loaded = loaded_tool_selections[3];
            for ([_]usize{ 4, 5 }) |next_index| {
                const next_tools = loaded_tool_selections[next_index];
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var session: protocol.Bounded(protocol.session_id_bytes) = .{};
                {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    var initial = try completeConfiguration("fallback-saved-create", "", workspace, "model-a");
                    initial.configuration.tools = try .of(original_tools);
                    initial.configuration.loaded_tools = try .of(original_loaded);
                    const created = try storage.configure(&initial, .{});
                    try std.testing.expect(created == .accepted);
                    try session.set(created.accepted.session.slice());
                    try store_testing.answerTestTurn(&storage, &tmp, session.slice(), "fallback-first", &.{.{ .encoded = "done", .decoded = "done" }});
                }
                {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    try expectLoadedRevision(&storage, session.slice(), 1, original_tools, original_loaded);
                    try expectCurrentLoadedRevision(&storage, session.slice(), 1);
                    try store_testing.answerTestTurn(&storage, &tmp, session.slice(), "fallback-resume-before", &.{.{ .encoded = "done", .decoded = "done" }});
                    try expectCurrentLoadedRevision(&storage, session.slice(), 1);

                    var update: wire_request.ConfigureCommand = .{};
                    try update.session.set(session.slice());
                    try update.key.set("fallback-label");
                    update.configuration.label.state = .value;
                    try update.configuration.label.value.set("Resumed subset");
                    try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
                    try expectLoadedRevision(&storage, session.slice(), 2, original_tools, original_loaded);
                    try expectCurrentLoadedRevision(&storage, session.slice(), 2);
                    try store_testing.answerTestTurn(&storage, &tmp, session.slice(), "fallback-resume-label", &.{.{ .encoded = "done", .decoded = "done" }});

                    try update.key.set("fallback-tools");
                    update.configuration.label.state = .omitted;
                    update.configuration.tools = try .of(next_tools);
                    try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
                    try expectLoadedRevision(&storage, session.slice(), 3, next_tools, next_tools);
                    try expectCurrentLoadedRevision(&storage, session.slice(), 3);
                    try expectLoadedRevision(&storage, session.slice(), 1, original_tools, original_loaded);
                    try expectLoadedRevision(&storage, session.slice(), 2, original_tools, original_loaded);
                    const old_offer = try store_testing.queryU64(&storage, "SELECT tool_set_id FROM model_call WHERE session_ref=?1 AND settings_revision=2", .{session.slice()});
                    try expectToolSetNames(&storage, old_offer, original_loaded);
                    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE session_ref=?1 AND settings_revision=1 AND tool_set_id=?2", .{ session.slice(), old_offer }));
                }
                {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    try expectLoadedRevision(&storage, session.slice(), 3, next_tools, next_tools);
                    try expectCurrentLoadedRevision(&storage, session.slice(), 3);
                    try submitTestMessage(&storage, &tmp, "fallback-resume-after", "fallback-resume-after", session.slice(), "continue");
                    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    var view: TestingPage = undefined;
                    view.open(&storage, binding);
                    defer view.close();
                    const settings = try shared_fixtures.testSettings(&view);
                    try std.testing.expectEqual(@as(u64, @intCast(next_tools.len)), settings.tool_count);
                    var tool: historical_domain.HistoricalTool = .{};
                    for (next_tools) |name| {
                        try std.testing.expect(try view.nextTool(&tool));
                        try std.testing.expectEqualStrings(name, tool.name.slice());
                    }
                    try std.testing.expect(!try view.nextTool(&tool));
                }
            }
        }
    }.run);
}

const MembershipOutcome = enum { accepted, removed, unknown };

const MembershipCase = struct {
    name: []const u8,
    outcome: MembershipOutcome = .accepted,
    offered: bool = true,
    loaded: bool = true,
    change_after_admission: bool = false,
    withdraw: bool = false,
};

fn configureMembership(storage: *Store, tools: []const []const u8, loaded: ?[]const []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var command = try store_testing.completeConfiguration("membership-config", "", try store_testing.canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    command.configuration.tools = try .of(tools);
    if (loaded) |names| command.configuration.loaded_tools = try .of(names);
    const reply = try storage.configure(&command, .{});
    try std.testing.expect(reply == .accepted);
    return reply.accepted.session;
}

fn expectReportedToolNames(value: std.json.Value, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, value.array.items.len);
    for (expected, value.array.items) |name, actual| try std.testing.expectEqualStrings(name, actual.string);
}

fn expectReportedToolsField(value: std.json.Value, expected: *const protocol.ToolsField) !void {
    try std.testing.expectEqual(@as(usize, expected.count), value.array.items.len);
    var names = expected.iterator();
    for (value.array.items) |actual| try std.testing.expectEqualStrings(names.next().?, actual.string);
    try std.testing.expect(names.next() == null);
}

fn expectFrozenToolNames(storage: *Store, binding: store_core.AttemptBinding, expected: []const []const u8) !void {
    var view: TestingPage = undefined;
    view.open(storage, binding);
    defer view.close();
    var settings: historical_domain.HistoricalSettings = undefined;
    try view.settings(&settings);
    try std.testing.expectEqual(@as(u64, expected.len), settings.tool_count);
    var tool: historical_domain.HistoricalTool = .{};
    for (expected) |name| {
        try std.testing.expect(try view.nextTool(&tool));
        try std.testing.expectEqualStrings(name, tool.name.slice());
    }
    try std.testing.expect(!try view.nextTool(&tool));
}

fn expectOfferStale(storage: *Store, session: []const u8, expected: bool) !void {
    const oracle = try store_testing.queryU64(storage, "SELECT CASE WHEN (" ++ tool_offer_domain.stale_oracle_sql ++ ") THEN 1 ELSE 0 END FROM session s" ++ tool_offer_domain.lane_join_sql ++ "WHERE s.session_ref=?1", .{session});
    const stale = try store_testing.queryU64(storage, "SELECT CASE WHEN (" ++ tool_offer_domain.stale_sql ++ ") THEN 1 ELSE 0 END FROM session s" ++ tool_offer_domain.lane_join_sql ++ "WHERE s.session_ref=?1", .{session});
    try std.testing.expectEqual(@as(u64, @intFromBool(expected)), oracle);
    try std.testing.expectEqual(oracle, stale);
}

fn expectFrozenDescription(storage: *Store, binding: AttemptBinding, name: []const u8, description: []const u8) !void {
    var view: TestingPage = undefined;
    view.open(storage, binding);
    defer view.close();
    var settings: historical_domain.HistoricalSettings = undefined;
    try view.settings(&settings);
    var tool: historical_domain.HistoricalTool = .{};
    while (try view.nextTool(&tool)) {
        if (!std.mem.eql(u8, tool.name.slice(), name)) continue;
        var bytes: [1024]u8 = undefined;
        var out = std.Io.Writer.fixed(&bytes);
        try shared_fixtures.readTestingContent(&view, tool.description, &out);
        return std.testing.expectEqualStrings(description, out.buffered());
    }
    return error.MissingFrozenTool;
}

test "Host installation accepts only valid records backed by the right owner" {
    const bash = tool_record.record(.bash).*;
    const digest = tool_record.recordDigest(&bash);
    try std.testing.expectError(error.InvalidHostToolSet, opening.hostSummary(&.{ .records = &.{bash}, .digests = &.{} }));
    try std.testing.expectError(error.InvalidHostToolSet, opening.hostSummary(&.{ .records = &.{bash}, .digests = &.{@splat(0)} }));
    try std.testing.expectError(error.InvalidHostToolSet, opening.hostSummary(&.{ .records = &.{ bash, bash }, .digests = &.{ digest, digest } }));
    for ([_]tool_record.Record{
        .{ .name = "unknown", .owner = .rui },
        .{ .name = "bash", .owner = .rui, .description = "Different handler." },
        .{ .name = "bash", .owner = .provider },
        .{ .name = "external", .owner = .mcp },
        .{ .name = "imported", .owner = .imported },
        .{ .name = "lane", .owner = .app },
    }) |record| {
        try std.testing.expectError(error.InvalidHostToolSet, opening.hostSummary(&.{ .records = &.{record}, .digests = &.{tool_record.recordDigest(&record)} }));
    }
}

test "Host installation bounds omitted defaults and fresh offers without rewriting frozen calls" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const empty: tool_record.HostToolSet = .{ .records = &.{}, .digests = &.{} };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &empty });
            defer storage.close() catch unreachable;
            const empty_id = storage.hostTools().set_id;
            try std.testing.expect(empty_id > 0);
            try expectToolSetNames(&storage, empty_id, &.{});
            const sets = try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set", .{});
            for (0..10) |_| try opening.saveHostToolSet(&storage, &empty);
            try std.testing.expectEqual(sets, try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set", .{}));
            var refs: [4][128]u8 = undefined;
            const bare = try createRoot(&storage, "bare", null, &refs[0]);
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "bare-message", bare), &.{});
            const lane = try createRoot(&storage, "lane", ask_app_tool, &refs[1]);
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "lane-message", lane), &.{"ask"});
            const explicit = try configureMembership(&storage, &.{}, null);
            const following = try createRoot(&storage, "following", null, &refs[2]);
            const records = [_]tool_record.Record{ tool_record.record(.bash).*, tool_record.record(.timer).* };
            const digests = [_][32]u8{ tool_record.recordDigest(&records[0]), tool_record.recordDigest(&records[1]) };
            try opening.saveHostToolSet(&storage, &.{ .records = records[0..1], .digests = digests[0..1] });
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "explicit", explicit.slice()), &.{});
            const first = try admitMessage(&storage, &tmp, "follow", following);
            try expectFrozenToolNames(&storage, first, &.{"bash"});
            try opening.saveHostToolSet(&storage, &.{ .records = &records, .digests = &digests });
            const partial = try createRoot(&storage, "partial", null, &refs[3]);
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "partial-message", partial), &.{ "bash", "timer" });
            var path: [protocol.max_workspace_bytes]u8 = undefined;
            var allowed = try completeConfiguration("allowed", "", try canonicalCwd(std.testing.io, &path), "model-a");
            allowed.configuration.tools = try .of(&.{"bash"});
            const granted = (try storage.configure(&allowed, .{})).accepted.session;
            const both: []const []const u8 = &.{ "bash", "timer" };
            for ([_][]const u8{ following, partial, explicit.slice(), granted.slice() }, [_][]const []const u8{ both, both, &.{}, &.{"bash"} }) |session, expected| {
                var listed = try shared_fixtures.testingListRow(&storage, &tmp, session);
                defer listed.deinit();
                try expectReportedToolNames(listed.get(&.{"tools"}), expected);
            }
            try opening.saveHostToolSet(&storage, &empty);
            try std.testing.expectEqual(empty_id, storage.hostTools().set_id);
            try expectOfferStale(&storage, granted.slice(), true);
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "withdrawn", granted.slice()), &.{});
            try expectFrozenToolNames(&storage, first, &.{"bash"});
            try allowed.key.set("missing");
            try std.testing.expectEqual(protocol.ConfigurationRejection.unknown_tool, (try storage.configure(&allowed, .{})).rejected.code);
        }
    }.run);
}

test "Host installation makes the rest of a grant usable when its loaded discovery tool disappears" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const allowed: []const []const u8 = &.{ "bash", "find_tools" };
            const session = try configureMembership(&storage, allowed, &.{"find_tools"});
            const bash = tool_record.record(.bash);
            try opening.saveHostToolSet(&storage, &.{ .records = bash[0..1], .digests = &.{tool_record.recordDigest(bash)} });
            const binding = try admitMessage(&storage, &tmp, "missing-discovery", session.slice());
            try expectFrozenToolNames(&storage, binding, &.{"bash"});
            const bytes = try shared_fixtures.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(bytes);
            const report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer report.deinit();
            const settings = report.value.object.get("session").?.object;
            try expectReportedToolNames(settings.get("tools").?, &.{"bash"});
            try expectReportedToolNames(settings.get("loaded_tools").?, &.{"bash"});
            const revisions = report.value.object.get("full").?.object.get("session_revisions").?.array.items;
            try expectReportedToolNames(revisions[0].object.get("tools").?, allowed);
            try expectReportedToolNames(revisions[0].object.get("loaded_tools").?, &.{"find_tools"});
        }
    }.run);
}

test "Host installation refreshes a saved built-in description without losing its loaded limit or changing prior calls" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            var prior = try opening.hostSummary(&tool_record.built_in_tool_set);
            const index = tool_record.built_in_tool_set.find("find_tools").?;
            prior.records[index].description = "Earlier discovery.";
            prior.digests[index] = tool_record.recordDigest(&prior.records[index]);
            const catalog: tool_record.HostToolSet = .{ .records = prior.records[0..prior.bundled], .digests = prior.digests[0..prior.bundled] };
            const digest = tool_set_domain.toolSetDigest(&catalog);
            _ = try opening.persist(&storage, .{ .offered = &catalog, .digest = &digest, .point = true }, &prior);
            const session = try configureMembership(&storage, &.{ "bash", "find_tools" }, &.{"find_tools"});
            const first = try admitMessage(&storage, &tmp, "before-upgrade", session.slice());
            try expectFrozenDescription(&storage, first, "find_tools", "Earlier discovery.");
            try settleItemsForTesting(&storage, &tmp, first, &.{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"}, "answer");
            try storage.close();
            opened = false;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            try expectOfferStale(&storage, session.slice(), true);
            const next = try admitMessage(&storage, &tmp, "after-upgrade", session.slice());
            try expectFrozenToolNames(&storage, next, &.{"find_tools"});
            try expectFrozenDescription(&storage, next, "find_tools", tool_record.catalog.find_tools_description);
            const historical = try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call o JOIN tool_set_member m ON m.tool_set_id=o.tool_set_id " ++
                "JOIN tool_record t ON t.tool_record_id=m.tool_record_id JOIN content c ON c.content_id=t.description_content_id " ++
                "WHERE o.operation_id=?1 AND t.name='find_tools' AND c.digest=?2", .{ first.operation_id, store_testing.Blob{ .bytes = &protocol.contentDigest("Earlier discovery.") } });
            try std.testing.expectEqual(@as(u64, 1), historical);
        }
    }.run);
}

test "Host installation offers a refreshed MCP schema only for the same server and remote name, including when granting a child tools" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Change = enum { schema, server, remote };
            for (std.enums.values(Change)) |change| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                const name = "docs__lookup";
                var external: tool_record.Record = .{ .name = name, .owner = .mcp, .server = "docs", .input_schema = "{}" };
                const host: tool_record.HostToolSet = .{ .records = &.{external}, .digests = &.{tool_record.recordDigest(&external)} };
                try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host });
                defer storage.close() catch unreachable;
                const session = try configureMembership(&storage, &.{name}, null);
                const first = try admitMessage(&storage, &tmp, "requested", session.slice());
                try expectFrozenToolNames(&storage, first, &.{name});
                try settleItemsForTesting(&storage, &tmp, first, &.{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"}, "answer");
                external.description = "New lookup.";
                external.input_schema = "{\"type\":\"object\"}";
                switch (change) {
                    .schema => {},
                    .server => external.server = "other",
                    .remote => external.remote_name = "lookup",
                }
                try opening.saveHostToolSet(&storage, &.{ .records = &.{external}, .digests = &.{tool_record.recordDigest(&external)} });
                const expected: []const []const u8 = if (change == .schema) &.{name} else &.{};
                try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "after-refresh", session.slice()), expected);
                for ([_]bool{ false, true }) |explicit| {
                    var buffer: [128]u8 = undefined;
                    const key = if (explicit) "explicit-refresh" else "default-refresh";
                    const child = try configureChild(&storage, key, session.slice(), if (explicit) &.{name} else null, &buffer);
                    if (explicit and change != .schema) {
                        try std.testing.expect(child == .rejected);
                        try std.testing.expectEqual(protocol.ConfigurationRejection.tools_not_in_parent, child.rejected);
                        continue;
                    }
                    try std.testing.expect(child == .accepted);
                    const call = try admitMessage(&storage, &tmp, if (explicit) "explicit-call" else "default-call", child.accepted);
                    try expectFrozenToolNames(&storage, call, if (explicit) expected else &.{});
                    if (explicit) try expectFrozenDescription(&storage, call, name, "New lookup.");
                }
            }
        }
    }.run);
}

test "model admission drops a retired Rui tool from a saved selection" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureMembership(&storage, &.{ "bash", "read_transcript", "watch_github" }, null);
            try store_testing.exec(&storage, "UPDATE tool_record SET name='read_action' WHERE owner='rui' AND name='read_transcript'", .{});
            try store_testing.exec(&storage, "UPDATE tool_record SET name='watch_github_pr' WHERE owner='rui' AND name='watch_github'", .{});
            try store_testing.exec(&storage, "UPDATE session_state SET offer_key=NULL", .{});
            try expectOfferStale(&storage, session.slice(), true);
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "retired-message", session.slice()), &.{"bash"});
        }
    }.run);
}

test "model admission replaces a loaded MCP record by name while leaving unloaded tools out" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var digests: [membership_records.len][32]u8 = undefined;
            const host = membershipToolSet(&digests);
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host });
            defer storage.close() catch unreachable;
            const loaded: []const []const u8 = &.{ "fetch_page", "find_tools" };
            const session = try configureMembership(&storage, &.{ "bash", "fetch_page", "find_tools" }, loaded);
            try expectOfferStale(&storage, session.slice(), false);
            const replacement = comptime testingHostToolRecords(&.{.{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Updated page reader.", .input_schema = "{\"type\":\"object\"}" }});
            var next_digests: [replacement.len][32]u8 = undefined;
            for (&replacement, &next_digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            try opening.saveHostToolSet(&storage, &.{ .records = &replacement, .digests = &next_digests });
            try expectOfferStale(&storage, session.slice(), true);
            const binding = try admitMessage(&storage, &tmp, "mcp-replaced", session.slice());
            try expectFrozenToolNames(&storage, binding, loaded);
            try expectFrozenDescription(&storage, binding, "fetch_page", "Updated page reader.");
        }
    }.run);
}

test "tool inspection distinguishes allowed loaded and frozen operation offers through edits" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var digests: [membership_records.len][32]u8 = undefined;
            const host_tool_set = membershipToolSet(&digests);
            const allowed: []const []const u8 = &.{ "bash", "fetch_page", "find_tools" };
            const loaded: []const []const u8 = &.{ "fetch_page", "find_tools" };
            const cases = [_]struct {
                allowed: []const []const u8,
                loaded: ?[]const []const u8,
                effective: []const []const u8,
                withdraw_mcp: bool = false,
            }{
                .{ .allowed = allowed, .loaded = loaded, .effective = loaded },
                .{ .allowed = allowed, .loaded = null, .effective = allowed },
                .{ .allowed = &.{}, .loaded = &.{}, .effective = &.{} },
                .{ .allowed = &.{"bash"}, .loaded = null, .effective = &.{"bash"} },
                .{ .allowed = allowed, .loaded = loaded, .effective = &.{"find_tools"}, .withdraw_mcp = true },
            };
            for (cases) |scenario| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
                defer storage.close() catch unreachable;
                const session = try configureMembership(&storage, scenario.allowed, scenario.loaded);
                if (scenario.withdraw_mcp) try opening.saveHostToolSet(&storage, &tool_defs.built_in_tool_set);
                try submitTestMessage(&storage, &tmp, "inspection-message", "inspection-message", session.slice(), "Inspect tool intent");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try expectFrozenToolNames(&storage, binding, scenario.effective);

                var update: wire_request.ConfigureCommand = .{};
                update.session = session;
                try update.key.set("inspection-edit");
                const next_allowed: []const []const u8 = &.{ "find_tools", "web_search" };
                const next_loaded: []const []const u8 = &.{"find_tools"};
                update.configuration.tools = try .of(next_allowed);
                update.configuration.loaded_tools = try .of(next_loaded);
                try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
                for ([_]protocol.ReportProfile{ .current, .full }) |profile| {
                    const bytes = try shared_fixtures.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, profile);
                    defer std.testing.allocator.free(bytes);
                    const report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                    defer report.deinit();
                    const settings = report.value.object.get("session").?.object;
                    try expectReportedToolNames(settings.get("tools").?, next_allowed);
                    try expectReportedToolNames(settings.get("loaded_tools").?, next_loaded);
                    if (profile == .full) {
                        const full = report.value.object.get("full").?.object;
                        const revisions = full.get("session_revisions").?.array.items;
                        try std.testing.expectEqual(@as(usize, 2), revisions.len);
                        try expectReportedToolNames(revisions[0].object.get("tools").?, scenario.allowed);
                        try expectReportedToolNames(revisions[0].object.get("loaded_tools").?, scenario.loaded orelse scenario.allowed);
                        try expectReportedToolNames(revisions[1].object.get("tools").?, next_allowed);
                        try expectReportedToolNames(revisions[1].object.get("loaded_tools").?, next_loaded);
                        const operations = full.get("model_operations").?.array.items;
                        try std.testing.expectEqual(@as(usize, 1), operations.len);
                        try std.testing.expectEqualStrings("1", operations[0].object.get("settings_revision").?.string);
                        const offered = operations[0].object.get("offered_tools") orelse return error.MissingFrozenOperationOffer;
                        try expectReportedToolNames(offered, scenario.effective);
                    }
                }
                try expectFrozenToolNames(&storage, binding, scenario.effective);
            }
        }
    }.run);
}

fn membershipCall(name: []const u8) TestingCall {
    const bash = std.mem.eql(u8, name, "bash");
    return .{
        .item_id = "membership-item",
        .name = name,
        .encoded_call_id = "membership-call",
        .decoded_call_id = "membership-call",
        .encoded_arguments = if (bash) "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\"}" else "{}",
        .decoded_arguments = if (bash) "{\"description\":\"Run\",\"cmd\":\"true\"}" else "{}",
    };
}

fn expectMembershipRemovedOutput(storage: *Store, binding: store_core.AttemptBinding) !void {
    const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqual(binding.turn_id, continuation.turn_id);
    var view: TestingPage = undefined;
    view.open(storage, continuation);
    defer view.close();
    var position: u64 = 0;
    while (try view.nextEntry(position)) |entry| {
        position = entry.position;
        if (entry.kind == .tool_results) break;
    } else return error.MissingToolResults;
    const result = (try view.nextToolResult()).?;
    var output: TestingReader = undefined;
    try view.openContent(result.output.?, &output);
    defer output.close();
    var buffer: [tool_defs.removed_tool_result.len + 1]u8 = undefined;
    const count = try output.read(0, &buffer);
    try std.testing.expectEqualStrings(tool_defs.removed_tool_result, buffer[0..count]);
    try std.testing.expect((try view.nextToolResult()) == null);
}

test "tool membership settlement covers builtin provider MCP withdrawn unknown and loaded tools" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var digests: [membership_records.len][32]u8 = undefined;
            const host_tool_set = membershipToolSet(&digests);
            const cases = [_]MembershipCase{
                .{ .name = "read_transcript" },
                .{ .name = "bash" },
                .{ .name = "web_search", .outcome = .unknown },
                .{ .name = "web_search", .outcome = .unknown, .withdraw = true },
                .{ .name = "fetch_page", .change_after_admission = true },
                .{ .name = "fetch_page", .outcome = .removed },
                .{ .name = "bash", .outcome = .removed },
                .{ .name = "never_offered", .outcome = .unknown, .offered = false },
                .{ .name = "fetch_page", .outcome = .unknown, .loaded = false, .change_after_admission = true },
            };
            for (cases) |test_case| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
                defer storage.close() catch unreachable;
                var offered = [_][]const u8{ test_case.name, "find_tools" };
                if (std.mem.lessThan(u8, offered[1], offered[0])) std.mem.swap([]const u8, &offered[0], &offered[1]);
                const discovery_only = &.{"find_tools"};
                const session = try configureMembership(&storage, if (test_case.offered) &offered else discovery_only, if (test_case.loaded) null else discovery_only);
                if (test_case.outcome == .removed or test_case.withdraw) {
                    var update: wire_request.ConfigureCommand = .{ .session = session };
                    try update.key.set("membership-withdraw");
                    update.configuration.tools = try .of(discovery_only);
                    try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
                }
                try store_testing.submitTestMessage(&storage, &tmp, "membership-input", "membership-message", session.slice(), "classify");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                if (test_case.change_after_admission) {
                    var update: wire_request.ConfigureCommand = .{ .session = session };
                    try update.key.set("membership-current-only");
                    if (test_case.loaded) {
                        update.configuration.tools = try .of(discovery_only);
                    } else {
                        update.configuration.loaded_tools = try .of(&offered);
                    }
                    try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call o JOIN session s ON s.session_ref=o.session_ref WHERE o.operation_id=?1 AND o.settings_revision<s.revision", .{binding.operation_id}));
                }
                const calls = [_]TestingCall{membershipCall(test_case.name)};
                const before = storage.testing_content_work.rounds;
                try settleCallsForTesting(&storage, &tmp, binding, "membership-output", &calls);
                const rounds = storage.testing_content_work.rounds - before;
                if (test_case.outcome == .removed and std.mem.eql(u8, test_case.name, "bash"))
                    try std.testing.expect(rounds <= 4);
                const accepted = test_case.outcome == .accepted;
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE operation_id=?1 AND call_ordinal=0 AND name_content_id IN (SELECT content_id FROM content WHERE digest=?2)", .{ binding.operation_id, store_testing.Blob{ .bytes = &protocol.contentDigest(test_case.name) } }));
                try std.testing.expectEqual(@as(u64, @intFromBool(accepted)), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE rejection_code IS NULL AND rejection_content_id IS NULL AND action_kind IS NOT NULL", .{}));
                try std.testing.expectEqual(@as(u64, @intFromBool(!accepted)), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE rejection_code='unknown_tool' AND rejection_content_id IS NOT NULL AND action_kind IS NULL", .{}));
                try std.testing.expectEqual(@as(u64, @intFromBool(accepted)), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE parent_operation_id=?1 AND call_ordinal=0 AND authorized=1 AND resolution_code IS NULL", .{binding.operation_id}));
                try std.testing.expectEqual(@as(u64, @intFromBool(accepted)), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation", .{}));
                if (test_case.outcome == .removed) try expectMembershipRemovedOutput(&storage, binding);
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "tool membership settlement answers SessionDamaged for an offered nonbuiltin with a corrupt owner" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var digests: [membership_records.len][32]u8 = undefined;
            const host_tool_set = membershipToolSet(&digests);
            for ([_][]const u8{ "rui", "provider" }) |owner| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
                defer storage.close() catch unreachable;
                const session = try configureMembership(&storage, &.{"fetch_page"}, null);
                try store_testing.submitTestMessage(&storage, &tmp, "membership-input", "membership-message", session.slice(), "classify");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                var detail: [64]u8 = undefined;
                try store_testing.exec(&storage, "UPDATE tool_set SET detail=?1", .{try std.fmt.bufPrint(&detail, "{{\"{s}\":[\"fetch_page\"]}}", .{owner})});
                const calls = [_]TestingCall{membershipCall("fetch_page")};
                try std.testing.expectError(error.SessionDamaged, settleCallsForTesting(&storage, &tmp, binding, "membership-corrupt", &calls));
                try std.testing.expect(!storage.isFenced());
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE call_ordinal IS NOT NULL", .{}));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation", .{}));
            }
        }
    }.run);
}

test "tool membership rejects MCP tool set shadows of every builtin name" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            for (tool_defs.built_in_tool_set.records, 0..) |builtin, index| {
                var shadow_records: [tool_defs.built_in_tool_set.records.len]tool_defs.Record = undefined;
                @memcpy(&shadow_records, tool_defs.built_in_tool_set.records);
                shadow_records[index].owner = .mcp;
                shadow_records[index].server = "docs";
                var shadow_digests: [shadow_records.len][32]u8 = undefined;
                for (&shadow_records, &shadow_digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
                const shadow: tool_defs.HostToolSet = .{ .records = &shadow_records, .digests = &shadow_digests };
                try std.testing.expectError(error.InvalidHostToolSet, opening.saveHostToolSet(&storage, &shadow));
                try std.testing.expect(!storage.isFenced());
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_record WHERE name=?1 AND owner='mcp'", .{builtin.name}));
            }
        }
    }.run);
}

test "MCP missing tools refuse create update creating Message and start_agent with one tool set rule" {
    try store_testing.forEachEngine(struct {
        fn check(reply: anytype, unavailable: bool, message: []const u8, replayed: bool) !void {
            try std.testing.expect(reply == .rejected);
            try std.testing.expectEqualStrings(if (unavailable) "mcp_server_unavailable" else "unknown_tool", @tagName(reply.rejected.code));
            var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer text.deinit();
            if (reply.rejected.message) |detail| try detail.write(&text.writer);
            try std.testing.expectEqualStrings(message, text.written());
            try std.testing.expectEqual(replayed, reply.rejected.replayed);
        }

        fn run(case: *store_testing.Case) !void {
            for (0..5) |mode| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer memory.deinit();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const records = comptime testingHostToolRecords(&.{.{ .name = "kept", .owner = .mcp, .server = "notes", .description = "Saved tool", .input_schema = "{\"type\":\"object\"}" }});
                var digests: [records.len][32]u8 = undefined;
                for (&records, &digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
                var host_tool_set = tool_defs.built_in_tool_set;
                if (mode == 2 or mode == 3) host_tool_set = .{ .records = &records, .digests = &digests };
                if (mode == 3) {
                    try opening.saveHostToolSet(&storage, &host_tool_set);
                    const saved = (try storage.readHostToolSet(memory.allocator())).?;
                    host_tool_set = saved.toolSet();
                }
                host_tool_set.configured_servers = switch (mode) {
                    0, 2, 3 => &.{"notes"},
                    1 => &.{ "notes", "other" },
                    else => &.{},
                };
                try opening.saveHostToolSet(&storage, &host_tool_set);
                const unavailable = mode < 2;
                const detail = if (mode == 1)
                    "spec.tools: lookup is not a known tool; MCP servers notes, other are unavailable and may provide it"
                else if (unavailable)
                    "spec.tools: lookup is not a known tool; MCP server notes is unavailable and may provide it"
                else
                    "spec.tools: lookup is not a known tool";
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                var create = try completeConfiguration("mcp-missing-parent", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
                const parent_names: []const []const u8 = if (mode == 2 or mode == 3) &.{ "kept", "start_agent" } else &.{"start_agent"};
                create.configuration.tools = try .of(parent_names);
                const parent = (try storage.configure(&create, .{})).accepted.session;

                try create.key.set("mcp-missing-create");
                create.configuration.tools = try .of(&.{ "bash", "lookup", "zz_absent" });
                try check(try storage.configure(&create, .{}), unavailable, detail, false);
                const before_replay = storage.testing_content_work.rounds;
                try check(try storage.configure(&create, .{}), unavailable, detail, true);
                try std.testing.expectEqual(1, storage.testing_content_work.rounds - before_replay);
                var update: wire_request.ConfigureCommand = .{ .session = parent };
                try update.key.set("mcp-missing-update");
                update.configuration.tools = create.configuration.tools;
                try check(try storage.configure(&update, .{}), unavailable, detail, false);
                try check(try storage.configure(&update, .{}), unavailable, detail, true);
                var message: wire_request.MessageCommand = .{ .configuration = create.configuration, .text = .{ .state = .value, .borrowed = "task".ptr, .length = 4, .digest = protocol.contentDigest("task") } };
                try message.key.set("mcp-missing-message");
                try check(storage.submitMessageWithModel(&message, null, .{}), unavailable, detail, false);
                try check(storage.submitMessageWithModel(&message, null, .{}), unavailable, detail, true);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                const unchanged = try storage.inspectSessionForTesting(parent.slice());
                try expectToolSetNames(&storage, unchanged.tool_set_id, parent_names);

                var child: wire_request.ConfigureCommand = .{};
                try child.key.set("mcp-missing-parent-create");
                child.configuration = try testingAgentSpec(&.{"lookup"}, "ask");
                child.configuration.parent.state = .value;
                try child.configuration.parent.value.set(parent.slice());
                try check(try storage.configure(&child, .{}), unavailable, detail, false);
                try check(try storage.configure(&child, .{}), unavailable, detail, true);
                var parent_message = message;
                try parent_message.key.set("mcp-missing-parent-message");
                parent_message.configuration = child.configuration;
                try check(storage.submitMessageWithModel(&parent_message, null, .{}), unavailable, detail, false);
                try check(storage.submitMessageWithModel(&parent_message, null, .{}), unavailable, detail, true);

                if (mode == 3) {
                    try child.key.set("mcp-kept-parent-create");
                    child.configuration.tools = try .of(&.{"kept"});
                    const created = try storage.configure(&child, .{});
                    try std.testing.expect(created == .accepted);
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND parent_ref=?2", .{ created.accepted.session.slice(), parent.slice() }));
                    try parent_message.key.set("mcp-kept-parent-message");
                    parent_message.configuration = child.configuration;
                    try create.key.set("mcp-kept-create");
                    create.configuration.tools = try .of(&.{"kept"});
                    try std.testing.expect(try storage.configure(&create, .{}) == .accepted);
                    try update.key.set("mcp-kept-update");
                    update.configuration.tools = try .of(&.{ "kept", "start_agent" });
                    try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
                }

                try submitTestMessage(&storage, &tmp, "mcp-parent-message", "mcp-parent-message", parent.slice(), "start a child");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const call: TestingCall = .{ .item_id = "missing-child", .name = "start_agent", .encoded_call_id = "missing-child", .decoded_call_id = "missing-child", .encoded_arguments = "{}", .decoded_arguments = "{}" };
                try settleCallsForTesting(&storage, &tmp, model, "mcp-child-calls", &.{call});
                const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                var spec = try testingAgentSpec(if (mode == 3) &.{"kept"} else &.{"lookup"}, "ask");
                const result = try storage.startAgent(action.binding, parent.slice(), "read", true, &spec, null, .{});
                if (mode == 3) {
                    try std.testing.expectEqual(command_domain.AgentStart.started, result);
                    try std.testing.expect(storage.submitMessageWithModel(&parent_message, null, .{}) == .accepted);
                    try message.key.set("mcp-kept-message");
                    message.configuration.?.tools = try .of(&.{"kept"});
                    try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
                } else {
                    try std.testing.expectEqual(command_domain.AgentStart.failed, result);
                    const text = if (unavailable)
                        try std.fmt.allocPrint(memory.allocator(), "{s} (mcp_server_unavailable). Nothing was started.", .{detail})
                    else
                        "spec.tools: lookup is not a known tool (unknown_tool). Nothing was started.";
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='failed' AND c.digest=?2", .{ action.binding.action_id, store_testing.Blob{ .bytes = &protocol.contentDigest(text) } }));
                }
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "a replayed missing-tool refusal keeps its code and reads the advisory from the current catalog" {
    try store_testing.forEachEngine(struct {
        fn messageText(allocator: std.mem.Allocator, reply: anytype) ![]u8 {
            var text: std.Io.Writer.Allocating = .init(allocator);
            defer text.deinit();
            if (reply.rejected.message) |detail| try detail.write(&text.writer);
            return text.toOwnedSlice();
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var host_tool_set = tool_defs.built_in_tool_set;
            host_tool_set.configured_servers = &.{"notes"};
            try opening.saveHostToolSet(&storage, &host_tool_set);
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("replay-catalog-parent", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            create.configuration.tools = try .of(&.{ "bash", "lookup" });
            try create.key.set("replay-catalog-create");
            const first = try storage.configure(&create, .{});
            try std.testing.expect(first == .rejected);
            try std.testing.expectEqualStrings("mcp_server_unavailable", @tagName(first.rejected.code));
            try std.testing.expect(!first.rejected.replayed);
            const first_text = try messageText(std.testing.allocator, first);
            defer std.testing.allocator.free(first_text);
            try std.testing.expectEqualStrings("spec.tools: lookup is not a known tool; MCP server notes is unavailable and may provide it", first_text);

            host_tool_set.configured_servers = &.{};
            try opening.saveHostToolSet(&storage, &host_tool_set);
            const replay = try storage.configure(&create, .{});
            try std.testing.expect(replay == .rejected);
            try std.testing.expectEqualStrings("mcp_server_unavailable", @tagName(replay.rejected.code));
            try std.testing.expect(replay.rejected.replayed);
            const replay_text = try messageText(std.testing.allocator, replay);
            defer std.testing.allocator.free(replay_text);
            try std.testing.expectEqualStrings("spec.tools: lookup is not a known tool", replay_text);
        }
    }.run);
}

test "a replaced Host tool set can be freed once the save returns" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);

            const records_source = comptime testingHostToolRecords(&.{.{ .name = "kept", .owner = .mcp, .server = "notes", .description = "Saved tool", .input_schema = "{\"type\":\"object\"}" }});
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            const first_records = try memory.allocator().dupe(tool_defs.Record, &records_source);
            const first_digests = try memory.allocator().alloc([32]u8, first_records.len);
            for (first_records, first_digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            var first: tool_defs.HostToolSet = .{
                .records = first_records,
                .digests = first_digests,
                .configured_servers = try memory.allocator().dupe([]const u8, &.{"notes"}),
            };
            try opening.saveHostToolSet(&storage, &first);

            var second = tool_defs.built_in_tool_set;
            second.configured_servers = &.{"notes"};
            try opening.saveHostToolSet(&storage, &second);
            memory.deinit();

            var create = try completeConfiguration("replaced-set-create", "", workspace, "model-a");
            create.configuration.tools = try .of(&.{ "bash", "lookup" });
            const reply = try storage.configure(&create, .{});
            try std.testing.expect(reply == .rejected);
            try std.testing.expectEqualStrings("mcp_server_unavailable", @tagName(reply.rejected.code));
            var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer text.deinit();
            if (reply.rejected.message) |detail| try detail.write(&text.writer);
            try std.testing.expectEqualStrings("spec.tools: lookup is not a known tool; MCP server notes is unavailable and may provide it", text.written());
            try std.testing.expectEqualDeep(second.unavailableServers(), storage.hostTools().unavailable);
            try std.testing.expectEqual(second.records.len, storage.hostTools().member_count);
        }
    }.run);
}

test "a model admission freezes an offer the Host's tool set no longer holds, and a later one reuses the set it saved" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const records = comptime testingHostToolRecords(&.{
                .{ .name = "read_page", .owner = .mcp, .server = "docs", .description = "Read a page.", .input_schema = "{\"type\":\"object\"}" },
                .{ .name = "write_page", .owner = .mcp, .server = "docs", .description = "Write a page.", .input_schema = "{\"type\":\"object\"}" },
            });
            const digests = comptime blk: {
                @setEvalBranchQuota(10_000_000);
                var out: [records.len][32]u8 = undefined;
                for (&records, &out) |*record, *digest| digest.* = tool_defs.recordDigest(record);
                break :blk out;
            };
            const host_tool_set: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var configure = try completeConfiguration("stale-offer-one", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            configure.configuration.tools = try .of(&.{ "read_page", "write_page" });
            const one = (try storage.configure(&configure, .{})).accepted.session;
            try configure.key.set("stale-offer-two");
            const two = (try storage.configure(&configure, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "stale-offer-input-one", "stale-offer-message-one", one.slice(), "one");
            try submitTestMessage(&storage, &tmp, "stale-offer-input-two", "stale-offer-message-two", two.slice(), "two");
            const offered = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT tool_set_id FROM head_settings session WHERE session_ref=?1", .{one.slice()});
            const kept = comptime testingHostToolRecords(&.{
                .{ .name = "read_page", .owner = .mcp, .server = "docs", .description = "Read a page.", .input_schema = "{\"type\":\"object\"}" },
            });
            const kept_digests = comptime blk: {
                @setEvalBranchQuota(10_000_000);
                var out: [kept.len][32]u8 = undefined;
                for (&kept, &out) |*record, *digest| digest.* = tool_defs.recordDigest(record);
                break :blk out;
            };
            const withdrawn: tool_defs.HostToolSet = .{ .records = &kept, .digests = &kept_digests };
            try opening.saveHostToolSet(&storage, &withdrawn);
            const sets = try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set", .{});

            const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(sets + 1, try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set", .{}));
            const frozen = try store_testing.queryU64(&storage, "SELECT tool_set_id FROM model_call WHERE operation_id=?1", .{first.operation_id});
            try std.testing.expect(frozen != offered);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set_member m JOIN tool_record t ON t.tool_record_id=m.tool_record_id WHERE m.tool_set_id=?1 AND t.name='read_page'", .{frozen}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set_member m JOIN tool_record t ON t.tool_record_id=m.tool_record_id WHERE m.tool_set_id=?1 AND t.name='write_page'", .{frozen}));

            const second = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(sets + 1, try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set", .{}));
            try std.testing.expectEqual(frozen, try store_testing.queryU64(&storage, "SELECT tool_set_id FROM model_call WHERE operation_id=?1", .{second.operation_id}));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "stop_action is offered exactly when it is loaded" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for (0..4) |mask| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                var configure = try completeConfiguration("paired-config", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
                configure.configuration.tools = try switch (mask) {
                    0 => @import("../../command_input.zig").ToolsField.of(&.{}),
                    1 => @import("../../command_input.zig").ToolsField.of(&.{"read_transcript"}),
                    2 => @import("../../command_input.zig").ToolsField.of(&.{"stop_action"}),
                    3 => @import("../../command_input.zig").ToolsField.of(&.{ "read_transcript", "stop_action" }),
                    else => unreachable,
                };
                const session = (try storage.configure(&configure, .{})).accepted.session;
                try submitTestMessage(&storage, &tmp, "paired-input", "paired-input", session.slice(), "check tools");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const frozen = try store_testing.queryU64(&storage, "SELECT tool_set_id FROM model_call WHERE operation_id=?1", .{model.operation_id});
                const count = try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set_member m JOIN tool_record t ON t.tool_record_id=m.tool_record_id WHERE m.tool_set_id=?1 AND t.name='stop_action'", .{frozen});
                try std.testing.expectEqual(@as(u64, if (mask & 2 != 0) 1 else 0), count);
            }
        }
    }.run);
}

test "the offer at the settings limit holds exactly the loaded tools" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const extras = comptime blk: {
                @setEvalBranchQuota(10_000_000);
                var records: [126]tool_defs.Record = undefined;
                const remaining_bytes = protocol.max_tool_list_name_bytes - "find_tools".len - "read_transcript".len;
                for (&records, 0..) |*record, i| {
                    const prefix = std.fmt.comptimePrint("stub{d:0>3}", .{i});
                    const length = remaining_bytes / records.len + @intFromBool(i < remaining_bytes % records.len);
                    record.* = .{
                        .name = prefix ++ @as([length - prefix.len]u8, @splat('x')),
                        .remote_name = prefix ++ @as([length - prefix.len]u8, @splat('x')),
                        .owner = .mcp,
                        .server = "docs",
                        .description = "Read a page.",
                        .input_schema = "{\"type\":\"object\"}",
                    };
                }
                break :blk records;
            };
            const records = comptime testingHostToolRecords(&extras);
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            const host_tools: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };
            for ([_]usize{ 127, 128 }) |count| {
                for ([_]bool{ false, true }) |explicit| {
                    for ([_]bool{ false, true }) |loaded_read| {
                        var tmp = std.testing.tmpDir(.{});
                        defer tmp.cleanup();
                        var storage: Store = undefined;
                        try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tools });
                        defer storage.close() catch unreachable;
                        var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                        var configure = try completeConfiguration("offer-limit", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
                        var allowed: protocol.ToolsField = .{ .state = .value };
                        var loaded: protocol.ToolsField = .{ .state = .value };
                        try allowed.insert("find_tools");
                        try loaded.insert("find_tools");
                        try allowed.insert("read_transcript");
                        if (loaded_read) try loaded.insert("read_transcript");
                        if (explicit) {
                            try allowed.insert("stop_action");
                            try loaded.insert("stop_action");
                        }
                        for (extras[0 .. count - 2 - @intFromBool(explicit)]) |record| {
                            try allowed.insert(record.name);
                            try loaded.insert(record.name);
                        }
                        if (count == protocol.max_tools and !explicit) {
                            try std.testing.expectEqual(protocol.max_tool_list_name_bytes, allowed.names.len - (allowed.count - 1));
                            var overflow = allowed;
                            try std.testing.expectError(error.InvalidJsonShape, overflow.insert("stop_action"));
                        }
                        configure.configuration.tools = allowed;
                        configure.configuration.loaded_tools = loaded;
                        const session = (try storage.configure(&configure, .{})).accepted.session;
                        try submitTestMessage(&storage, &tmp, "offer-limit-input", "offer-limit-input", session.slice(), "check");
                        const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                        var page: TestingPage = undefined;
                        page.open(&storage, binding);
                        defer page.close();
                        var settings: historical_domain.HistoricalSettings = undefined;
                        try page.settings(&settings);
                        const expected = count - @as(usize, @intFromBool(!loaded_read));
                        try std.testing.expectEqual(@as(u64, @intCast(expected)), settings.tool_count);
                        for ([_]protocol.ReportProfile{ .current, .full }) |profile| {
                            const bytes = try shared_fixtures.testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, profile);
                            defer std.testing.allocator.free(bytes);
                            const report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                            defer report.deinit();
                            const current = report.value.object.get("session").?.object;
                            try expectReportedToolsField(current.get("tools").?, &allowed);
                            try expectReportedToolsField(current.get("loaded_tools").?, &loaded);
                            if (profile == .full) {
                                const full = report.value.object.get("full").?.object;
                                const revisions = full.get("session_revisions").?.array.items;
                                try std.testing.expectEqual(@as(usize, 1), revisions.len);
                                try expectReportedToolsField(revisions[0].object.get("tools").?, &allowed);
                                try expectReportedToolsField(revisions[0].object.get("loaded_tools").?, &loaded);
                                const operations = full.get("model_operations").?.array.items;
                                try std.testing.expectEqual(@as(usize, 1), operations.len);
                                const offered = operations[0].object.get("offered_tools").?.array.items;
                                try std.testing.expectEqual(expected, offered.len);
                                var previous: []const u8 = "";
                                var name_bytes: usize = 0;
                                var tool: historical_domain.HistoricalTool = .{};
                                for (offered) |item| {
                                    const name = item.string;
                                    try std.testing.expect(std.mem.lessThan(u8, previous, name));
                                    try std.testing.expect(loaded.contains(name));
                                    try std.testing.expect(try page.nextTool(&tool));
                                    try std.testing.expectEqualStrings(name, tool.name.slice());
                                    previous = name;
                                    name_bytes += name.len;
                                }
                                try std.testing.expect(!try page.nextTool(&tool));
                                if (count == protocol.max_tools and !explicit and loaded_read) {
                                    try std.testing.expectEqual(@import("../../tool_name.zig").max_list_name_bytes, name_bytes);
                                }
                            }
                        }
                        try std.testing.expect(!storage.isFenced());
                    }
                }
            }
        }
    }.run);
}

test "creation receipts retain maximum configured and loaded tools" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const extras = comptime blk: {
                @setEvalBranchQuota(10_000_000);
                var records: [127]tool_defs.Record = undefined;
                const bytes = protocol.max_tool_list_name_bytes - "find_tools".len;
                for (&records, 0..) |*record, index| {
                    const prefix = std.fmt.comptimePrint("stub{d:0>3}", .{index});
                    const length = bytes / records.len + @intFromBool(index < bytes % records.len);
                    record.* = .{
                        .name = prefix ++ @as([length - prefix.len]u8, @splat('x')),
                        .remote_name = prefix ++ @as([length - prefix.len]u8, @splat('x')),
                        .owner = .mcp,
                        .server = "docs",
                        .description = "Read a page.",
                        .input_schema = "{\"type\":\"object\"}",
                    };
                }
                break :blk records;
            };
            const records = comptime testingHostToolRecords(&extras);
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            const host_tools: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };
            var allowed: protocol.ToolsField = .{ .state = .value };
            try allowed.insert("find_tools");
            for (extras) |record| try allowed.insert(record.name);
            try std.testing.expectEqual(protocol.max_tools, allowed.count);
            try std.testing.expectEqual(protocol.max_tool_list_name_bytes, allowed.names.len - (allowed.count - 1));
            var expected: [@import("../../tool_name.zig").max_names_bytes]u8 = undefined;
            const expected_names = expected[0..allowed.names.len];
            for (allowed.names.slice(), expected_names) |byte, *out| out.* = if (byte == ' ') ',' else byte;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("large-tools-config", "", workspace, "model-a");
            create.configuration.tools = allowed;
            create.configuration.loaded_tools = allowed;
            var message: wire_request.MessageCommand = .{ .configuration = create.configuration };
            try message.key.set("large-tools-message");
            message.text = try shared_fixtures.testingBytesContent(&tmp, "large-tools-input", "initial");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;
            var config_session: protocol.Bounded(protocol.max_session_bytes) = undefined;
            var message_session: protocol.Bounded(protocol.max_session_bytes) = undefined;
            {
                var storage: Store = undefined;
                try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tools });
                defer storage.close() catch unreachable;
                var configured_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                const configured = try storage.configureInto(&create, &configured_receipt, .{});
                var submitted_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                const submitted = storage.submitMessageWithModelInto(&message, null, &submitted_receipt, .{});
                try std.testing.expect(configured == .accepted and submitted == .accepted);
                config_session = configured.accepted.session;
                message_session = submitted.accepted.session;
                try check(configured.accepted.configuration, expected_names);
                try check(submitted.accepted.configuration, expected_names);
            }
            {
                var storage: Store = undefined;
                try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tools });
                defer storage.close() catch unreachable;
                var configured_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                const configured = try storage.configureInto(&create, &configured_receipt, .{});
                var submitted_receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                const submitted = storage.submitMessageWithModelInto(&message, null, &submitted_receipt, .{});
                try std.testing.expect(configured == .accepted and configured.accepted.replayed);
                try std.testing.expect(submitted == .accepted and submitted.accepted.replayed);
                try std.testing.expectEqualStrings(config_session.slice(), configured.accepted.session.slice());
                try std.testing.expectEqualStrings(message_session.slice(), submitted.accepted.session.slice());
                try check(configured.accepted.configuration, expected_names);
                try check(submitted.accepted.configuration, expected_names);
            }
        }

        fn check(receipt: ?*const @import("../../creation_receipt.zig").Configuration, expected: []const u8) !void {
            try std.testing.expect(receipt != null);
            try std.testing.expectEqualStrings(expected, receipt.?.tools.slice());
            try std.testing.expectEqualStrings(expected, receipt.?.loaded_tools.slice());
        }
    }.run);
}

test "SH-118 a tool record read back from the Store through the offer, the selection and readHostToolSet has the digest it was saved with" {
    try store_testing.forEachEngine(struct {
        fn run(engine: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try store_testing.completeConfiguration("app-policy-config", "", try store_testing.canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            const declaration = "[{\"name\":\"ask\",\"description\":\"Ask the app.\",\"input_schema\":{\"type\":\"object\"},\"replay\":\"safe\",\"restart_limit\":2,\"wait_ms\":5000}]";
            declareAppTools(&create.configuration, declaration);
            const reply = try storage.configure(&create, .{});
            try std.testing.expect(reply == .accepted);
            const app_set = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT app_tool_set_id FROM head_settings session WHERE session_ref=?1", .{reply.accepted.session.slice()});
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_record WHERE owner='app' AND name='ask' AND replay='safe' AND restart_limit=2 AND wait_ms=5000", .{}));

            const decl_arena = try std.testing.allocator.alloc(u8, app_tools.arena_bytes);
            defer std.testing.allocator.free(decl_arena);
            var decl_fixed: std.heap.FixedBufferAllocator = .init(decl_arena);
            const declared = app_tools.parse(decl_fixed.allocator(), declaration).declared;
            const saved_digest = tool_record.recordDigest(&declared.records[0]);

            const names = try command_input.ToolsField.of(&.{"ask"});
            var offer: tool_offer_domain.Freeze = .{};
            var scratch_detail: tool_set_domain.SelectionDetail = .{};
            var selection: tool_set_domain.SavedSelection = savedSelection(&names, &scratch_detail);
            try storage.readToolDigestsForTesting(app_set, &offer, &selection);
            var offered: ?[32]u8 = null;
            for (offer.projection.members[0..offer.projection.count]) |member| {
                if (std.mem.eql(u8, member.name.slice(), "ask")) offered = member.digest;
            }
            try std.testing.expectEqualSlices(u8, &saved_digest, &(offered orelse return error.TestUnexpectedResult));
            var expected_set: tool_record.SetDigest = .init();
            expected_set.add(&saved_digest);
            const expected_selection = expected_set.final();
            try std.testing.expectEqualSlices(u8, &expected_selection, &(try selection.selection(&scratch_detail)).digest);
        }
    }.run);
}

fn savedSelection(names: *const command_input.ToolsField, detail: *tool_set_domain.SelectionDetail) tool_set_domain.SavedSelection {
    return .of(names, @ptrCast(detail.bytes[0..@sizeOf(tool_set_domain.SavedSelection.Digests)]));
}

const SavedCatalogCheck = struct {
    expected: tool_record.HostToolSet,
    index: usize = 0,
    description: []const u8 = "",
    schema: []const u8 = "",
    missing: ?usize = null,
    abort: bool = false,

    fn emit(self: *SavedCatalogCheck, event: Store.SavedToolEvent) !void {
        switch (event) {
            .header => |header| try self.beginRecord(header),
            .text => |part| try self.writeText(part.field, part.bytes),
            .digest => |digest| try self.endRecord(digest),
        }
    }

    fn beginRecord(self: *SavedCatalogCheck, header: Store.SavedToolHeader) !void {
        const record = self.expected.records[self.index];
        try std.testing.expectEqualStrings(record.name, header.name);
        try std.testing.expectEqualStrings(record.storedRemoteName(), header.remote_name);
        try std.testing.expectEqualStrings(record.server, header.server);
        try std.testing.expectEqual(record.owner, header.owner);
        try std.testing.expectEqual(record.description.len, header.description_len);
        try std.testing.expectEqual(record.input_schema.len, header.input_schema_len);
        try std.testing.expectEqual(self.missing == self.index, header.description_unavailable);
        try std.testing.expectEqual(self.missing == self.index, header.input_schema_unavailable);
        self.description = record.description;
        self.schema = record.input_schema;
    }

    fn writeText(self: *SavedCatalogCheck, field: tool_record.Text, bytes: []const u8) !void {
        if (self.abort) return error.SinkStopped;
        const left = switch (field) {
            .description => &self.description,
            .input_schema => blk: {
                try std.testing.expectEqual(0, self.description.len);
                break :blk &self.schema;
            },
        };
        try std.testing.expect(bytes.len > 0 and std.mem.startsWith(u8, left.*, bytes));
        left.* = left.*[bytes.len..];
    }

    fn endRecord(self: *SavedCatalogCheck, digest: [32]u8) !void {
        try std.testing.expectEqual(0, self.description.len + self.schema.len);
        try std.testing.expectEqualSlices(u8, &self.expected.digests[self.index], &digest);
        self.index += 1;
    }
};

test "saved host tool visitor batches small records and streams across content chunks" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const builtins = tool_record.built_in_tool_set.records;
            const extra = 65;
            var names: [extra][8]u8 = undefined;
            var records: [builtins.len + extra]tool_record.Record = undefined;
            @memcpy(records[0..builtins.len], builtins);
            for (records[builtins.len..], &names, 0..) |*record, *name, index| {
                record.* = .{ .name = try std.fmt.bufPrint(name, "page_{d:0>3}", .{index}), .owner = .mcp, .server = "docs", .description = name, .input_schema = "{\"type\":\"object\"}" };
            }
            records[builtins.len].description = "";
            const long = try std.testing.allocator.alloc(u8, 2 * @import("../schema.zig").content_chunk_bytes + 7);
            defer std.testing.allocator.free(long);
            @memset(long, 'z');
            records[records.len - 1].description = long;
            store_testing.sortHostToolRecords(&records);
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tool_record.recordDigest(record);
            const host: tool_record.HostToolSet = .{ .records = &records, .digests = &digests };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host });
            defer storage.close() catch unreachable;
            var check: SavedCatalogCheck = .{ .expected = host };
            const memory = try std.testing.allocator.alloc(u8, 256 * 1024);
            defer std.testing.allocator.free(memory);
            var scratch = std.heap.FixedBufferAllocator.init(memory);
            const rounds = shared_fixtures.ViewRounds.start(&storage);
            const Shape = shared_fixtures.RoundMeter.QueryShape;
            const before = Shape.snapshot(&storage);
            try storage.visitSavedHostTools(scratch.allocator(), &check, SavedCatalogCheck.emit);
            const taken = rounds.taken();
            const shape = Shape.snapshot(&storage).since(before);
            try std.testing.expectEqual(records.len, check.index);
            const pages = (records.len + tool_set_domain.host_tool_record_batch - 1) / tool_set_domain.host_tool_record_batch;
            try std.testing.expectEqual(1 + 2 * pages, shape.access_passes);
            try std.testing.expectEqual(4, taken.content_rounds);
            if (storage.kind() == .mysql) {
                try std.testing.expectEqual(4, shape.content_queries);
                try std.testing.expectEqual(shape.expected(), shape.queries);
            }
            var stopped: SavedCatalogCheck = .{ .expected = host, .abort = true };
            try std.testing.expectError(error.SinkStopped, storage.visitSavedHostTools(std.testing.allocator, &stopped, SavedCatalogCheck.emit));
            try std.testing.expectError(error.OutOfMemory, storage.visitSavedHostTools(std.testing.failing_allocator, &stopped, SavedCatalogCheck.emit));
            scratch.reset();
            try std.testing.expectError(error.OutOfMemory, storage.readHostToolSet(scratch.allocator()));
            const materialized = try std.testing.allocator.alloc(u8, 1024 * 1024);
            defer std.testing.allocator.free(materialized);
            var fixed = std.heap.FixedBufferAllocator.init(materialized);
            {
                var saved = (try storage.readHostToolSet(fixed.allocator())).?;
                defer saved.deinit(fixed.allocator());
                try std.testing.expect(saved.toolSet().valid());
                try std.testing.expectEqualSlices([32]u8, &digests, saved.digests);
            }
            fixed.reset();
            try opening.saveHostToolSet(&storage, &tool_record.built_in_tool_set);
            var prior = try storage.readToolSet(fixed.allocator(), tool_set_domain.toolSetDigest(&host));
            defer prior.deinit(fixed.allocator());
            try std.testing.expect(prior.toolSet().valid());
            try std.testing.expectEqualSlices([32]u8, &digests, prior.digests);
            try std.testing.expectError(error.ContentNotFound, storage.readToolSet(std.testing.failing_allocator, @splat(0)));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "saved host tool visitor fences false counts, ordinal gaps, bad remote names and damaged content" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const records = store_testing.hostToolRecordsWith(&.{.{ .name = "zz_page", .owner = .mcp, .server = "docs", .description = "A distinct saved tool.", .input_schema = "{}" }});
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tool_record.recordDigest(record);
            const host: tool_record.HostToolSet = .{ .records = &records, .digests = &digests };
            for ([_]enum { visit, host, digest }{ .visit, .host, .digest }) |reader| {
                for ([_]enum { count, gap, remote, private, digest }{ .count, .gap, .remote, .private, .digest }) |damage| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host });
                    defer storage.close() catch unreachable;
                    const set = try store_testing.queryU64(&storage, "SELECT host_tool_set_id FROM store WHERE slot=1", .{});
                    const id = try store_testing.queryU64(&storage, "SELECT description_content_id FROM tool_record WHERE name='zz_page'", .{});
                    switch (damage) {
                        .count => try store_testing.exec(&storage, "UPDATE tool_set SET member_count=9223372036854775807 WHERE tool_set_id=?1", .{set}),
                        .gap => try store_testing.exec(&storage, "UPDATE tool_set_member SET ordinal=999 WHERE tool_set_id=?1 AND ordinal=0", .{set}),
                        .remote => try store_testing.exec(&storage, "UPDATE tool_record SET remote_name='wrong' WHERE name='zz_page'", .{}),
                        .private => try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{id}),
                        .digest => try store_testing.exec(&storage, "UPDATE content SET digest=?1 WHERE content_id=?2", .{ store_testing.Blob{ .bytes = &protocol.contentDigest("damaged") }, id }),
                    }
                    switch (reader) {
                        .visit => {
                            var check: SavedCatalogCheck = .{ .expected = host };
                            try std.testing.expectError(error.CorruptStore, storage.visitSavedHostTools(std.testing.allocator, &check, SavedCatalogCheck.emit));
                            try std.testing.expect(check.index < records.len);
                        },
                        .host => try std.testing.expectError(error.CorruptStore, storage.readHostToolSet(std.testing.allocator)),
                        .digest => try std.testing.expectError(error.CorruptStore, storage.readToolSet(std.testing.allocator, tool_set_domain.toolSetDigest(&host))),
                    }
                    try std.testing.expect(storage.isFenced());
                }
            }
        }
    }.run);
}

test "a host tool whose description and schema a database team deleted reads back with stand-ins, through readHostToolSet, the offer and the selection" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const gone: tool_record.Record = .{ .name = "gone_tool", .owner = .mcp, .server = "docs", .description = "Gone tool #2371.", .input_schema = "{\"type\":\"object\",\"title\":\"gone #2371\"}" };
            const records = store_testing.hostToolRecordsWith(&.{gone});
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tool_record.recordDigest(record);
            const host: tool_record.HostToolSet = .{ .records = &records, .digests = &digests };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host });
            defer storage.close() catch unreachable;
            inline for (.{ "description_content_id", "input_schema_content_id" }) |column| {
                const content_id = try store_testing.queryU64(&storage, "SELECT " ++ column ++ " FROM tool_record WHERE name='gone_tool'", .{});
                if (storage.kind() == .mysql) try store_testing.withoutForeignKeys(&storage, "UPDATE content SET head=NULL WHERE content_id=?1", .{content_id});
                try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
            }

            var saved = (try storage.readHostToolSet(std.testing.allocator)).?;
            defer saved.deinit(std.testing.allocator);
            try std.testing.expect(!storage.isFenced());
            const at = saved.toolSet().find("gone_tool").?;
            var check: SavedCatalogCheck = .{ .expected = saved.toolSet(), .missing = at };
            try storage.visitSavedHostTools(std.testing.allocator, &check, SavedCatalogCheck.emit);
            try std.testing.expectEqual(saved.records.len, check.index);
            var by_digest = try storage.readToolSet(std.testing.allocator, tool_set_domain.toolSetDigest(&host));
            defer by_digest.deinit(std.testing.allocator);
            try std.testing.expect(by_digest.toolSet().valid());
            try std.testing.expectEqualSlices([32]u8, saved.digests, by_digest.digests);
            try std.testing.expectEqualSlices(store_core.SavedHostToolSet.Unavailable, saved.unavailable, by_digest.unavailable);
            const stand_in: tool_record.Record = .{ .name = "gone_tool", .owner = .mcp, .server = "docs", .description = "", .input_schema = "{\"type\":\"object\"}" };
            try std.testing.expectEqualStrings(stand_in.description, saved.records[at].description);
            try std.testing.expectEqualStrings(stand_in.input_schema, saved.records[at].input_schema);
            try std.testing.expectEqual(store_core.SavedHostToolSet.Unavailable{ .description = true, .input_schema = true }, saved.unavailable[at]);
            const kept = saved.toolSet().find("bash").?;
            try std.testing.expectEqual(store_core.SavedHostToolSet.Unavailable{}, saved.unavailable[kept]);
            try std.testing.expectEqualSlices(u8, &tool_record.recordDigest(&stand_in), &saved.digests[at]);

            const set = try store_testing.queryU64(&storage, "SELECT host_tool_set_id FROM store WHERE slot=1", .{});
            const names = try command_input.ToolsField.of(&.{"gone_tool"});
            var offer: tool_offer_domain.Freeze = .{};
            var scratch_detail: tool_set_domain.SelectionDetail = .{};
            var selection: tool_set_domain.SavedSelection = savedSelection(&names, &scratch_detail);
            try storage.readToolDigestsForTesting(set, &offer, &selection);
            var offered: ?[32]u8 = null;
            for (offer.projection.members[0..offer.projection.count]) |member| {
                if (std.mem.eql(u8, member.name.slice(), "gone_tool")) offered = member.digest;
            }
            try std.testing.expectEqualSlices(u8, &saved.digests[at], &(offered orelse return error.TestUnexpectedResult));
            var expected: tool_record.SetDigest = .init();
            expected.add(&saved.digests[at]);
            try std.testing.expectEqualSlices(u8, &expected.final(), &(try selection.selection(&scratch_detail)).digest);
        }
    }.run);
}

fn declareAppTools(configuration: *wire_request.Configuration, bytes: []const u8) void {
    configuration.app_tools = .{ .state = .value, .borrowed = bytes.ptr, .length = bytes.len, .digest = protocol.contentDigest(bytes) };
}

test "a lane root whose tools are exactly its declared app tools saves them as one set" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const declared = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}},{\"name\":\"tell\",\"description\":\"Tell.\",\"input_schema\":{\"type\":\"object\"}}]";
            for ([_][]const u8{ "app-only", "app-only-again" }) |key| {
                var create = try store_testing.completeConfiguration(key, "", workspace, "model-a");
                create.configuration.tools = try .of(&.{ "ask", "tell" });
                declareAppTools(&create.configuration, declared);
                const reply = try storage.configure(&create, .{});
                try std.testing.expect(reply == .accepted);
                const root = reply.accepted.session.slice();
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT count(*) FROM head_settings session WHERE session_ref=?1 AND app_tool_set_id=tool_set_id", .{root}));
            }
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE tool.owner='app'", .{}));
        }
    }.run);
}

test "SH-144 a lane root saves its app tools as one set; replacing, clearing and a child's refusal hold on both engines" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const first = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"},\"replay\":\"safe\",\"restart_limit\":2,\"wait_ms\":5000}]";
            const second = "[{\"name\":\"other\",\"description\":\"Other.\",\"input_schema\":{\"type\":\"object\"}}]";
            var create = try store_testing.completeConfiguration("app-root", "", workspace, "model-a");
            declareAppTools(&create.configuration, first);
            const root_reply = try storage.configure(&create, .{});
            try std.testing.expect(root_reply == .accepted);
            const root = root_reply.accepted.session.slice();
            const first_set = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT app_tool_set_id FROM head_settings session WHERE session_ref=?1", .{root});
            try std.testing.expect(first_set > 0);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT member_count FROM tool_set WHERE tool_set_id=?1", .{first_set}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_record WHERE owner='app' AND name='ask' AND replay='safe' AND restart_limit=2 AND wait_ms=5000", .{}));
            const decl_arena = try std.testing.allocator.alloc(u8, app_tools.arena_bytes);
            defer std.testing.allocator.free(decl_arena);
            var decl_fixed: std.heap.FixedBufferAllocator = .init(decl_arena);
            const declared = app_tools.parse(decl_fixed.allocator(), first).declared;
            var expected_set: tool_record.SetDigest = .init();
            expected_set.add(&tool_record.recordDigest(&declared.records[0]));
            const set_names = try command_input.ToolsField.of(&.{"ask"});
            var offer: tool_offer_domain.Freeze = .{};
            var scratch_detail: tool_set_domain.SelectionDetail = .{};
            var selection: tool_set_domain.SavedSelection = savedSelection(&set_names, &scratch_detail);
            try storage.readToolDigestsForTesting(first_set, &offer, &selection);
            try std.testing.expectEqualSlices(u8, &expected_set.final(), &(try selection.selection(&scratch_detail)).digest);
            const replay = try storage.configure(&create, .{});
            try std.testing.expect(replay.accepted.replayed);
            try std.testing.expectEqual(first_set, try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT app_tool_set_id FROM head_settings session WHERE session_ref=?1", .{root}));

            var replace: wire_request.ConfigureCommand = .{};
            try replace.key.set("app-root-replace");
            try replace.session.set(root);
            declareAppTools(&replace.configuration, second);
            try std.testing.expect((try storage.configure(&replace, .{})) == .accepted);
            const second_set = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT app_tool_set_id FROM head_settings session WHERE session_ref=?1", .{root});
            try std.testing.expect(second_set != first_set);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.session_changes ++ "SELECT count(*) FROM session_change WHERE session_ref=?1 AND field='app_tools'", .{root}));

            var clear: wire_request.ConfigureCommand = .{};
            try clear.key.set("app-root-clear");
            try clear.session.set(root);
            declareAppTools(&clear.configuration, "[]");
            try std.testing.expect((try storage.configure(&clear, .{})) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT count(*) FROM head_settings session WHERE session_ref=?1 AND app_tool_set_id IS NULL", .{root}));

            const oversized = try std.testing.allocator.alloc(u8, app_tools.max_document_bytes + 1);
            defer std.testing.allocator.free(oversized);
            @memset(oversized, ' ');
            var too_large: wire_request.ConfigureCommand = .{};
            try too_large.key.set("app-root-too-large");
            try too_large.session.set(root);
            declareAppTools(&too_large.configuration, oversized);
            try std.testing.expectEqual(protocol.ConfigurationRejection.app_tools_too_large, (try storage.configure(&too_large, .{})).rejected.code);

            var child: wire_request.ConfigureCommand = .{};
            try child.key.set("app-child");
            child.configuration = try shared_fixtures.testingAgentSpec(&.{}, "bypass");
            child.configuration.parent.state = .value;
            try child.configuration.parent.value.set(root);
            child.configuration.model.state = .value;
            try child.configuration.model.value.set("model-a");
            declareAppTools(&child.configuration, second);
            const refused = try storage.configure(&child, .{});
            try std.testing.expectEqual(protocol.ConfigurationRejection.app_tools_on_child, refused.rejected.code);
            try child.key.set("app-child-empty");
            declareAppTools(&child.configuration, "[]");
            const refused_empty = try storage.configure(&child, .{});
            try std.testing.expectEqual(protocol.ConfigurationRejection.app_tools_on_child, refused_empty.rejected.code);
        }
    }.run);
}

const declared_counts = [_]usize{ 1, 8, app_tools.max_records };

fn writeAppDeclaration(buffer: []u8, count: usize, tag: []const u8, wait_ms: u32) ![]const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    try writer.writeByte('[');
    for (0..count) |index| {
        if (index != 0) try writer.writeByte(',');
        try writer.print(
            "{{\"name\":\"tool-{d:0>2}\",\"description\":\"Tool {s} {d}.\",\"input_schema\":{{\"type\":\"object\"}},\"wait_ms\":{d}}}",
            .{ index, tag, index, wait_ms },
        );
    }
    try writer.writeByte(']');
    return writer.buffered();
}

fn expectAppSetReadsBack(storage: *Store, root: []const u8, document: []const u8, count: usize) !void {
    const set = try store_testing.queryU64(storage, store_testing.head_settings ++ "SELECT app_tool_set_id FROM head_settings session WHERE session_ref=?1", .{root});
    try std.testing.expect(set > 0);
    try std.testing.expectEqual(@as(u64, count), try store_testing.queryU64(storage, "SELECT member_count FROM tool_set WHERE tool_set_id=?1", .{set}));
    const decl_arena = try std.testing.allocator.alloc(u8, app_tools.arena_bytes);
    defer std.testing.allocator.free(decl_arena);
    var decl_fixed: std.heap.FixedBufferAllocator = .init(decl_arena);
    const declared = app_tools.parse(decl_fixed.allocator(), document).declared;
    var expected_set: tool_record.SetDigest = .init();
    var names: [app_tools.max_records][]const u8 = undefined;
    for (declared.records, 0..) |*record, index| {
        expected_set.add(&tool_record.recordDigest(record));
        names[index] = record.name;
    }
    const set_names = try command_input.ToolsField.of(names[0..count]);
    var offer: tool_offer_domain.Freeze = .{};
    var scratch_detail: tool_set_domain.SelectionDetail = .{};
    var selection: tool_set_domain.SavedSelection = savedSelection(&set_names, &scratch_detail);
    try storage.readToolDigestsForTesting(set, &offer, &selection);
    try std.testing.expectEqualSlices(u8, &expected_set.final(), &(try selection.selection(&scratch_detail)).digest);
}

test "SH-145 a lane root saves a declared app tool set of every supported size on create and configure, fresh or with stored texts" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var document: [app_tools.max_document_bytes]u8 = undefined;
            var tag_buffer: [32]u8 = undefined;
            var key_buffer: [64]u8 = undefined;
            for (declared_counts) |count| {
                const fresh_create = try writeAppDeclaration(&document, count, try std.fmt.bufPrint(&tag_buffer, "c{d}-create", .{count}), 1000);
                var create = try store_testing.completeConfiguration(try std.fmt.bufPrint(&key_buffer, "sh125-create-fresh-{d}", .{count}), "", workspace, "model-a");
                declareAppTools(&create.configuration, fresh_create);
                const created = try storage.configure(&create, .{});
                try std.testing.expect(created == .accepted);
                try expectAppSetReadsBack(&storage, created.accepted.session.slice(), fresh_create, count);

                const stored_create = try writeAppDeclaration(&document, count, try std.fmt.bufPrint(&tag_buffer, "c{d}-create", .{count}), 2000);
                var repeat = try store_testing.completeConfiguration(try std.fmt.bufPrint(&key_buffer, "sh125-create-stored-{d}", .{count}), "", workspace, "model-a");
                declareAppTools(&repeat.configuration, stored_create);
                const repeated = try storage.configure(&repeat, .{});
                try std.testing.expect(repeated == .accepted);
                try expectAppSetReadsBack(&storage, repeated.accepted.session.slice(), stored_create, count);

                const fresh_configure = try writeAppDeclaration(&document, count, try std.fmt.bufPrint(&tag_buffer, "c{d}-configure", .{count}), 1000);
                var plain = try store_testing.completeConfiguration(try std.fmt.bufPrint(&key_buffer, "sh125-plain-fresh-{d}", .{count}), "", workspace, "model-a");
                const plain_root = try storage.configure(&plain, .{});
                try std.testing.expect(plain_root == .accepted);
                const fresh_root = plain_root.accepted.session.slice();
                var configure: wire_request.ConfigureCommand = .{};
                try configure.key.set(try std.fmt.bufPrint(&key_buffer, "sh125-configure-fresh-{d}", .{count}));
                try configure.session.set(fresh_root);
                declareAppTools(&configure.configuration, fresh_configure);
                try std.testing.expect((try storage.configure(&configure, .{})) == .accepted);
                try expectAppSetReadsBack(&storage, fresh_root, fresh_configure, count);

                const stored_configure = try writeAppDeclaration(&document, count, try std.fmt.bufPrint(&tag_buffer, "c{d}-configure", .{count}), 2000);
                var plain_again = try store_testing.completeConfiguration(try std.fmt.bufPrint(&key_buffer, "sh125-plain-stored-{d}", .{count}), "", workspace, "model-a");
                const stored_plain_root = try storage.configure(&plain_again, .{});
                try std.testing.expect(stored_plain_root == .accepted);
                const stored_root = stored_plain_root.accepted.session.slice();
                var stored: wire_request.ConfigureCommand = .{};
                try stored.key.set(try std.fmt.bufPrint(&key_buffer, "sh125-configure-stored-{d}", .{count}));
                try stored.session.set(stored_root);
                declareAppTools(&stored.configuration, stored_configure);
                try std.testing.expect((try storage.configure(&stored, .{})) == .accepted);
                try expectAppSetReadsBack(&storage, stored_root, stored_configure, count);
            }
        }
    }.run);
}

const two_app_tools = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}},{\"name\":\"other\",\"description\":\"Other.\",\"input_schema\":{\"type\":\"object\"}}]";
const ask_app_tool = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}}]";

const Offered = struct {
    count: usize = 0,
    names: [@import("../../tool_name.zig").max_offered_tools]@FieldType(historical_domain.HistoricalTool, "name") = undefined,
    owners: [@import("../../tool_name.zig").max_offered_tools]@FieldType(historical_domain.HistoricalTool, "owner") = undefined,

    fn owner(self: *const Offered, name: []const u8) ?@FieldType(historical_domain.HistoricalTool, "owner") {
        for (self.names[0..self.count], self.owners[0..self.count]) |*candidate, kind| {
            if (std.mem.eql(u8, candidate.slice(), name)) return kind;
        }
        return null;
    }
};

fn admitMessage(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8, session: []const u8) !AttemptBinding {
    try submitTestMessage(storage, tmp, key, key, session, "question");
    return (try storage.admitNextModelAttempt(.{})).?.permit.binding;
}

fn offerOf(storage: *Store, binding: AttemptBinding, out: *Offered) !void {
    var view: TestingPage = undefined;
    view.open(storage, binding);
    defer view.close();
    var settings: historical_domain.HistoricalSettings = undefined;
    try view.settings(&settings);
    try std.testing.expect(try view.validateOutputsStep());
    _ = try view.coverage();
    view.expectTools(.all);
    out.* = .{};
    var tool: historical_domain.HistoricalTool = .{};
    while (try view.nextTool(&tool)) : (out.count += 1) {
        out.names[out.count] = tool.name;
        out.owners[out.count] = tool.owner;
    }
    try std.testing.expectEqual(settings.tool_count, out.count);
}

fn createRoot(storage: *Store, key: []const u8, declaration: ?[]const u8, buffer: []u8) ![]const u8 {
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var create = try store_testing.completeConfiguration(key, "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    create.configuration.tools = .{};
    if (declaration) |document| declareAppTools(&create.configuration, document);
    const reply = try storage.configure(&create, .{});
    try std.testing.expect(reply == .accepted);
    return copyRef(buffer, reply.accepted.session.slice());
}

fn copyRef(buffer: []u8, ref: []const u8) []const u8 {
    @memcpy(buffer[0..ref.len], ref);
    return buffer[0..ref.len];
}

const ChildReply = union(enum) { accepted: []const u8, rejected: protocol.ConfigurationRejection };

fn configureChild(storage: *Store, key: []const u8, parent: []const u8, tools: ?[]const []const u8, buffer: []u8) !ChildReply {
    var child: wire_request.ConfigureCommand = .{};
    try child.key.set(key);
    child.configuration = try shared_fixtures.testingAgentSpec(&.{}, "ask");
    child.configuration.tools = if (tools) |names| try .of(names) else .{};
    child.configuration.parent.state = .value;
    try child.configuration.parent.value.set(parent);
    child.configuration.model.state = .value;
    try child.configuration.model.value.set("model-a");
    const reply = try storage.configure(&child, .{});
    return switch (reply) {
        .accepted => |accepted| .{ .accepted = copyRef(buffer, accepted.session.slice()) },
        .rejected => |refused| .{ .rejected = refused.code },
        .conflict, .session_damaged, .infrastructure_failure, .busy => error.TestUnexpectedResult,
    };
}

test "SH-161 a lane root's model request carries every app tool its lane declares, beside the Host tools" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "sh148-root", two_app_tools, &buffer);
            var offer: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh148-message", root), &offer);
            try std.testing.expectEqual(tool_record.Owner.app, offer.owner("ask").?);
            try std.testing.expectEqual(tool_record.Owner.app, offer.owner("other").?);
            try std.testing.expect(offer.owner("bash") != null);
        }
    }.run);
}

test "SH-162 a lane root that declares no app tools offers none, as a Host without app tools does" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "sh149-root", null, &buffer);
            var offer: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh149-message", root), &offer);
            try std.testing.expect(offer.owner("ask") == null);
            try std.testing.expect(offer.owner("bash") != null);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT count(*) FROM head_settings session WHERE session_ref=?1 AND app_tool_set_id IS NOT NULL", .{root}));
        }
    }.run);
}

test "SH-163 a re-declare changes the next request's tools, and the admitted request keeps the records it was made with" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "sh150-root", two_app_tools, &buffer);
            try expectOfferStale(&storage, root, true);
            const first = try admitMessage(&storage, &tmp, "sh150-first", root);
            var before: Offered = undefined;
            try offerOf(&storage, first, &before);
            var replace: wire_request.ConfigureCommand = .{};
            try replace.key.set("sh150-replace");
            try replace.session.set(root);
            declareAppTools(&replace.configuration, ask_app_tool);
            try std.testing.expect((try storage.configure(&replace, .{})) == .accepted);
            var still: Offered = undefined;
            try offerOf(&storage, first, &still);
            try std.testing.expect(still.owner("other") != null);
            const items = [_][]const u8{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"};
            try settleItemsForTesting(&storage, &tmp, first, &items, "answer");
            var after: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh150-second", root), &after);
            try std.testing.expect(after.owner("ask") != null);
            try std.testing.expect(after.owner("other") == null);
            try std.testing.expect(before.owner("other") != null);
        }
    }.run);
}

test "a child grant pins delegated MCP records across schema changes" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var digests: [membership_records.len][32]u8 = undefined;
            const host = membershipToolSet(&digests);
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host });
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            const names: []const []const u8 = &.{ "fetch_page", "find_tools" };
            const root = try configureMembership(&storage, names, &.{"find_tools"});
            var child_buffer: [128]u8 = undefined;
            const child = (try configureChild(&storage, "mcp-grant", root.slice(), names, &child_buffer)).accepted;
            var defaults_buffer: [128]u8 = undefined;
            const defaults = (try configureChild(&storage, "mcp-defaults", root.slice(), null, &defaults_buffer)).accepted;
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "independent-defaults", defaults), &.{"find_tools"});
            try storage.close();
            opened = false;
            const replacement = comptime testingHostToolRecords(&.{.{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Updated page reader.", .input_schema = "{\"type\":\"object\"}" }});
            var next_digests: [replacement.len][32]u8 = undefined;
            for (&replacement, &next_digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            const changed: tool_defs.HostToolSet = .{ .records = &replacement, .digests = &next_digests };
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &changed });
            opened = true;
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "mcp-new-offer", child), &.{"find_tools"});
            var edit: wire_request.ConfigureCommand = .{};
            try edit.session.set(child);
            try edit.key.set("mcp-upgrade");
            edit.configuration.tools = try .of(names);
            try std.testing.expectEqual(.tools_not_in_parent, (try storage.configure(&edit, .{})).rejected.code);
            var nested: [128]u8 = undefined;
            try std.testing.expectEqual(.tools_not_in_parent, (try configureChild(&storage, "mcp-delegate", child, names, &nested)).rejected);
        }
    }.run);
}

test "model admission pins a child app grant across host shadow, replacement and lane clear" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var refs: [4][128]u8 = undefined;
            const root = try createRoot(&storage, "app-offer-root", two_app_tools, &refs[0]);
            const names: []const []const u8 = &.{ "ask", "bash" };
            const shadowed = (try configureChild(&storage, "app-shadowed", root, names, &refs[1])).accepted;
            const replaced = (try configureChild(&storage, "app-replaced", root, names, &refs[2])).accepted;
            const cleared = (try configureChild(&storage, "app-cleared", root, names, &refs[3])).accepted;

            try expectOfferStale(&storage, shadowed, false);
            const shadow = comptime testingHostToolRecords(&.{.{ .name = "ask", .owner = .mcp, .server = "notes", .description = "Host ask.", .input_schema = "{\"type\":\"object\"}" }});
            var digests: [shadow.len][32]u8 = undefined;
            for (&shadow, &digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            try opening.saveHostToolSet(&storage, &.{ .records = &shadow, .digests = &digests });
            try expectOfferStale(&storage, shadowed, true);
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "app-shadow-message", shadowed), &.{"bash"});
            try opening.saveHostToolSet(&storage, &tool_defs.built_in_tool_set);

            var update: wire_request.ConfigureCommand = .{};
            try update.session.set(root);
            try update.key.set("app-replace");
            declareAppTools(&update.configuration, "[{\"name\":\"ask\",\"description\":\"Ask again.\",\"input_schema\":{\"type\":\"object\"}}]");
            try std.testing.expect((try storage.configure(&update, .{})) == .accepted);
            try expectOfferStale(&storage, replaced, true);
            const binding = try admitMessage(&storage, &tmp, "app-replace-message", replaced);
            try expectFrozenToolNames(&storage, binding, &.{"bash"});
            var edit: wire_request.ConfigureCommand = .{};
            try edit.session.set(replaced);
            try edit.key.set("app-replacement-refused");
            edit.configuration.tools = try .of(names);
            try std.testing.expectEqual(protocol.ConfigurationRejection.tools_not_in_parent, (try storage.configure(&edit, .{})).rejected.code);

            try update.key.set("app-clear");
            declareAppTools(&update.configuration, "[]");
            try std.testing.expect((try storage.configure(&update, .{})) == .accepted);
            try expectOfferStale(&storage, cleared, true);
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "app-clear-message", cleared), &.{"bash"});
        }
    }.run);
}

test "SH-164 omitted child tools do not grant the serving lane" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var root_buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "sh151-root", two_app_tools, &root_buffer);
            var child_buffer: [128]u8 = undefined;
            const child = (try configureChild(&storage, "sh151-child", root, null, &child_buffer)).accepted;
            var offer: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh151-message", child), &offer);
            try std.testing.expect(offer.owner("ask") == null);
            try std.testing.expect(offer.owner("other") == null);
        }
    }.run);
}

test "MCP discovery respects the saved protocol before and after a Host refresh" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const records = comptime testingHostToolRecords(&.{
                .{ .name = "clock", .owner = .mcp, .server = "notes", .description = "Chronometer", .input_schema = "{\"type\":\"object\"}" },
                .{ .name = "curr_time", .owner = .mcp, .server = "notes", .description = "Chronometer", .input_schema = "{\"type\":\"object\"}" },
                .{ .name = "other", .owner = .mcp, .server = "notes", .description = "Chronometer", .input_schema = "{\"type\":\"object\"}" },
            });
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            const host: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };
            var served: protocol.Served = .{};
            try served.put(protocol.servedEntry(.codex, .chatgpt_device));
            for ([_]bool{ true, false }) |refresh| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = served });
                defer storage.close() catch unreachable;
                if (!refresh) try opening.saveHostToolSet(&storage, &host);
                var path: [protocol.max_workspace_bytes]u8 = undefined;
                const efforts = [_][]const u8{ "high", "persistent" };
                var sessions: [2]protocol.Bounded(protocol.max_session_bytes) = .{ .{}, .{} };
                for (efforts, &sessions) |effort, *session| {
                    var create = try completeConfiguration(effort, "", try canonicalCwd(std.testing.io, &path), "gpt-6.3-astra");
                    create.configuration.tools = .{};
                    create.configuration.reasoning_effort.state = .value;
                    try create.configuration.reasoning_effort.value.set(effort);
                    const result = try storage.configure(&create, .{});
                    try std.testing.expect(result == .accepted);
                    try session.set(result.accepted.session.slice());
                }
                if (refresh) try opening.saveHostToolSet(&storage, &host);
                for (efforts, &sessions) |effort, *session| {
                    const first = try admitMessage(&storage, &tmp, session.slice(), session.slice());
                    try settleCallsForTesting(&storage, &tmp, first, effort, &.{.{
                        .item_id = "find",
                        .name = "find_tools",
                        .encoded_call_id = "find",
                        .decoded_call_id = "find",
                        .encoded_arguments = "{\\\"words\\\":\\\"chronometer\\\"}",
                        .decoded_arguments = "{\"words\":\"chronometer\"}",
                    }});
                    const find = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                    try std.testing.expect(find.tool == .find_tools);
                    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer arena.deinit();
                    var words: @import("../../find_tools_words.zig").FindTools = .{ .count = 1 };
                    words.words[0] = "chronometer";
                    try storage.findTools(find.binding, arena.allocator(), &words, null, .{});
                    const persistent = std.mem.eql(u8, effort, "persistent");
                    const saved = (try store_core.readSessionForTesting(&storage, session.slice())).?;
                    for ([_]u64{ saved.tool_set_id, saved.loaded_tool_set_id orelse saved.tool_set_id }) |set| {
                        const external = try store_testing.queryU64(&storage, "SELECT count(*) FROM tool_set_member m JOIN tool_record t ON t.tool_record_id=m.tool_record_id WHERE m.tool_set_id=?1 AND t.owner='mcp'", .{set});
                        try std.testing.expectEqual(@as(u64, if (persistent) 1 else 3), external);
                    }
                    var offer: Offered = undefined;
                    try offerOf(&storage, (try storage.admitNextModelAttempt(.{})).?.permit.binding, &offer);
                    try std.testing.expectEqual(tool_record.Owner.mcp, offer.owner("other").?);
                    if (persistent) {
                        try std.testing.expect(offer.owner("clock") == null);
                        try std.testing.expectEqual(tool_record.Owner.rui, offer.owner("curr_time").?);
                    } else {
                        try std.testing.expectEqual(tool_record.Owner.mcp, offer.owner("clock").?);
                        try std.testing.expectEqual(tool_record.Owner.mcp, offer.owner("curr_time").?);
                    }
                }
            }
        }
    }.run);
}

test "a child's effective app offer respects the saved protocol at creation and after lane updates" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var served: protocol.Served = .{};
            try served.put(protocol.servedEntry(.codex, .chatgpt_device));
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = served });
            defer storage.close() catch unreachable;
            const apps =
                \\[{"name":"clock","description":"App clock.","input_schema":{"type":"object"}},
                \\ {"name":"curr_time","description":"App time.","input_schema":{"type":"object"}},
                \\ {"name":"other","description":"Other.","input_schema":{"type":"object"}}]
            ;
            for ([_]bool{ false, true }) |later| {
                var buffer: [128]u8 = undefined;
                const root = try createRoot(&storage, if (later) "later-root" else "initial-root", if (later) null else apps, &buffer);
                var children: [2]protocol.Bounded(protocol.max_session_bytes) = .{ .{}, .{} };
                const efforts = [_][]const u8{ "high", "persistent" };
                for (efforts, &children) |effort, *session| {
                    var child: wire_request.ConfigureCommand = .{};
                    var key: [64]u8 = undefined;
                    try child.key.set(try std.fmt.bufPrint(&key, "child-{s}-{s}", .{ root, effort }));
                    child.configuration = try shared_fixtures.testingAgentSpec(&.{"bash"}, "ask");
                    child.configuration.parent.state = .value;
                    try child.configuration.parent.value.set(root);
                    child.configuration.model.state = .value;
                    try child.configuration.model.value.set("gpt-6.3-astra");
                    child.configuration.reasoning_effort.state = .value;
                    try child.configuration.reasoning_effort.value.set(effort);
                    const result = try storage.configure(&child, .{});
                    try std.testing.expect(result == .accepted);
                    try session.set(result.accepted.session.slice());
                }
                if (later) {
                    var update: wire_request.ConfigureCommand = .{};
                    try update.key.set("later-apps");
                    try update.session.set(root);
                    declareAppTools(&update.configuration, apps);
                    try std.testing.expect((try storage.configure(&update, .{})) == .accepted);
                }
                for (efforts, &children) |effort, *session| {
                    const persistent = std.mem.eql(u8, effort, "persistent");
                    var offer: Offered = undefined;
                    try offerOf(&storage, try admitMessage(&storage, &tmp, session.slice(), session.slice()), &offer);
                    try std.testing.expect(offer.owner("other") == null);
                    if (persistent) {
                        try std.testing.expect(offer.owner("clock") == null);
                        try std.testing.expectEqual(tool_record.Owner.rui, offer.owner("curr_time").?);
                    } else {
                        try std.testing.expect(offer.owner("clock") == null);
                        try std.testing.expect(offer.owner("curr_time") == null);
                    }
                }
            }
        }
    }.run);
}

test "SH-165 a child offers only the app tools explicitly granted" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var root_buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "sh152-root", two_app_tools, &root_buffer);
            var named_buffer: [128]u8 = undefined;
            const named = (try configureChild(&storage, "sh152-named", root, &.{ "ask", "bash" }, &named_buffer)).accepted;
            var host_buffer: [128]u8 = undefined;
            const host = (try configureChild(&storage, "sh152-host", root, &.{"bash"}, &host_buffer)).accepted;
            var named_offer: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh152-named-message", named), &named_offer);
            try std.testing.expect(named_offer.owner("ask") != null);
            try std.testing.expect(named_offer.owner("other") == null);
            var host_offer: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh152-host-message", host), &host_offer);
            try std.testing.expect(host_offer.owner("ask") == null);
            try std.testing.expect(host_offer.owner("other") == null);
            var limited_buffer: [128]u8 = undefined;
            const limited = (try configureChild(&storage, "sh165-subset", root, &.{ "ask", "find_tools" }, &limited_buffer)).accepted;
            var load: wire_request.ConfigureCommand = .{};
            try load.session.set(limited);
            try load.key.set("sh165-ungranted");
            load.configuration.loaded_tools = try .of(&.{ "find_tools", "other" });
            try std.testing.expectEqual(.loaded_tools_not_in_tools, (try storage.configure(&load, .{})).rejected.code);
            try load.key.set("sh165-only-find");
            load.configuration.loaded_tools = try .of(&.{"find_tools"});
            try std.testing.expect((try storage.configure(&load, .{})) == .accepted);
            const first = try admitMessage(&storage, &tmp, "sh165-subset-message", limited);
            try expectFrozenToolNames(&storage, first, &.{"find_tools"});
            const frozen = try store_testing.queryU64(&storage, "SELECT tool_set_id FROM model_call WHERE operation_id=?1", .{first.operation_id});
            try settleCallsForTesting(&storage, &tmp, first, "sh165-discover", &.{.{
                .item_id = "find",
                .name = "find_tools",
                .encoded_call_id = "find",
                .decoded_call_id = "find",
                .encoded_arguments = "{\\\"words\\\":\\\"ask other\\\"}",
                .decoded_arguments = "{\"words\":\"ask other\"}",
            }});
            const find = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            try std.testing.expect(find.tool == .find_tools);
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var words: @import("../../find_tools_words.zig").FindTools = .{ .count = 2 };
            words.words[0] = "ask";
            words.words[1] = "other";
            try storage.findTools(find.binding, arena.allocator(), &words, null, .{});
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try expectFrozenToolNames(&storage, next, &.{ "ask", "find_tools" });
            try std.testing.expectEqual(frozen, try store_testing.queryU64(&storage, "SELECT tool_set_id FROM model_call WHERE operation_id=?1", .{first.operation_id}));
        }
    }.run);
}

test "SH-166 a child that names an app tool its lane lacks is refused by name" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var root_buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "sh153-root", two_app_tools, &root_buffer);
            var child_buffer: [128]u8 = undefined;
            const reply = try configureChild(&storage, "sh153-child", root, &.{ "bash", "missing_tool" }, &child_buffer);
            try std.testing.expectEqual(protocol.ConfigurationRejection.unknown_tool, reply.rejected);
        }
    }.run);
}

test "SH-167 a child names only the app tools its parent offers; a parent that narrows to one refuses the other" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var root_buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "sh154-root", two_app_tools, &root_buffer);
            var narrow: wire_request.ConfigureCommand = .{};
            try narrow.key.set("sh154-narrow");
            try narrow.session.set(root);
            narrow.configuration.tools = try .of(&.{ "ask", "bash" });
            try std.testing.expect((try storage.configure(&narrow, .{})) == .accepted);
            var offer: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh154-root-message", root), &offer);
            try std.testing.expect(offer.owner("ask") != null);
            try std.testing.expect(offer.owner("other") == null);
            var other_buffer: [128]u8 = undefined;
            const reply = try configureChild(&storage, "sh154-child-other", root, &.{ "bash", "other" }, &other_buffer);
            try std.testing.expectEqual(protocol.ConfigurationRejection.tools_not_in_parent, reply.rejected);
            var ask_buffer: [128]u8 = undefined;
            _ = try configureChild(&storage, "sh154-child-ask", root, &.{ "ask", "bash" }, &ask_buffer);
        }
    }.run);
}

test "SH-168 a grandchild cannot acquire undelegated tools from its serving lane" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var root_buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "sh155-root", two_app_tools, &root_buffer);
            var child_buffer: [128]u8 = undefined;
            const child = (try configureChild(&storage, "sh155-child", root, null, &child_buffer)).accepted;
            var grandchild_buffer: [128]u8 = undefined;
            const refused = try configureChild(&storage, "sh155-widen", child, &.{"ask"}, &grandchild_buffer);
            try std.testing.expectEqual(protocol.ConfigurationRejection.tools_not_in_parent, refused.rejected);
            const grandchild = (try configureChild(&storage, "sh155-grandchild", child, null, &grandchild_buffer)).accepted;
            var offer: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh155-message", grandchild), &offer);
            try std.testing.expect(offer.owner("ask") == null);
            try std.testing.expect(offer.owner("other") == null);
        }
    }.run);
}

test "SH-169 a Session whose lane declares no app set is never stale for its app offer" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "sh156-root", null, &buffer);
            try expectOfferStale(&storage, root, false);
        }
    }.run);
}

test "SH-171 a detached child with an empty grant keeps its lane without acquiring app tools" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var root_buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "sh158-root", two_app_tools, &root_buffer);
            try submitTestMessage(&storage, &tmp, "sh158-message", "sh158-key", root, "start a child");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const arguments = "{\"task\":\"read\",\"attached\":false,\"spec\":{\"model\":\"model-a\",\"connection\":\"codex\",\"effort\":null,\"compactAt\":100000,\"tools\":[],\"permissionMode\":\"ask\"}}";
            const encoded = try std.json.Stringify.valueAlloc(arena.allocator(), arguments, .{});
            var calls = [_]TestingCall{.{ .item_id = "sh158-item", .name = "start_agent", .encoded_call_id = "sh158-call", .decoded_call_id = "sh158-call", .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = arguments }};
            try settleCallsForTesting(&storage, &tmp, model, "sh158-calls", &calls);
            const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            const core_tools = @import("../../core_tools.zig");
            const start = try arena.allocator().create(core_tools.StartAgent);
            try std.testing.expect(try core_tools.checkStartAgent(arena.allocator(), arguments, start) == .accepted);
            const Capture = struct {
                child: protocol.Bounded(protocol.session_id_bytes) = .{},
                fn call(context: *anyopaque, admission: Store.MessageAdmission) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.child.set(admission.session) catch unreachable;
                }
            };
            var capture: Capture = .{};
            try std.testing.expect(try storage.startAgent(action.binding, root, start.task, start.attached, &start.configuration, .{ .context = &capture, .call = Capture.call }, .{}) == .started);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND creator_ref=?2 AND parent_ref IS NULL AND app_lane=?2", .{ capture.child.slice(), root }));
            var edit: wire_request.ConfigureCommand = .{};
            try edit.key.set("sh158-widen");
            try edit.session.set(capture.child.slice());
            edit.configuration.tools = try .of(&.{"ask"});
            try std.testing.expectEqual(protocol.ConfigurationRejection.tools_not_in_parent, (try storage.configure(&edit, .{})).rejected.code);
            var offer: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh158-child-message", capture.child.slice()), &offer);
            try std.testing.expect(offer.owner("ask") == null);
            try std.testing.expect(offer.owner("other") == null);
        }
    }.run);
}

const app_wait_text = "No app claimed this call within 15 minutes.";

const Home = struct { index: u8, count: u8 };

const AppCall = struct { root: []const u8, operation: AttemptBinding, action_id: u64 };

fn appCall(storage: *Store, tmp: *std.testing.TmpDir, key: []const u8, mode: []const u8, declaration: []const u8, buffer: []u8) !AppCall {
    return appCallOn(storage, tmp, null, key, mode, declaration, buffer);
}

fn appCallOn(storage: *Store, tmp: *std.testing.TmpDir, home: ?Home, key: []const u8, mode: []const u8, declaration: []const u8, buffer: []u8) !AppCall {
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var name_buffer: [64]u8 = undefined;
    var key_buffer: [64]u8 = undefined;
    const draws: usize = if (home) |fixed| store_testing.homeDraws(fixed.count) else 1;
    for (0..draws) |index| {
        const name = if (home) |_| try std.fmt.bufPrint(&name_buffer, "{s}-{d}", .{ key, index }) else key;
        var create = try completeConfiguration(try std.fmt.bufPrint(&key_buffer, "{s}-root", .{name}), "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
        create.configuration.tools = .{};
        try create.configuration.permission_mode.value.set(mode);
        declareAppTools(&create.configuration, declaration);
        const reply = try storage.configure(&create, .{});
        try std.testing.expect(reply == .accepted);
        if (home) |fixed| {
            const id: change_ring.Id = reply.accepted.session.slice()[0..change_ring.id_bytes].*;
            if (store_slice.home(&id, fixed.count) != fixed.index) continue;
        }
        const root = copyRef(buffer, reply.accepted.session.slice());
        const operation = try admitMessage(storage, tmp, try std.fmt.bufPrint(&key_buffer, "{s}-message", .{name}), root);
        var calls = [_]TestingCall{.{ .item_id = "app-item", .name = "ask", .encoded_call_id = "app-call", .decoded_call_id = "app-call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
        try settleCallsForTesting(storage, tmp, operation, try std.fmt.bufPrint(&key_buffer, "{s}-calls", .{name}), &calls);
        return .{ .root = root, .operation = operation, .action_id = try store_testing.queryU64(storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{operation.operation_id}) };
    }
    return error.TestUnexpectedResult;
}

fn waitUntil(storage: *Store, action_id: u64) !?u64 {
    const set = try store_testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND app_wait_until IS NOT NULL", .{action_id});
    if (set == 0) return null;
    return try store_testing.queryU64(storage, "SELECT app_wait_until FROM action_operation WHERE action_id=?1", .{action_id});
}

fn resolutionText(storage: *Store, action_id: u64, expected: []const u8) !void {
    const id = try store_testing.queryU64(storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{action_id});
    try shared_fixtures.expectContent(storage, try shared_fixtures.testingContentReference(storage, id), expected);
}

test "SH-172 after an app call's wait ends, the next model request carries the text the model reads" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const call = try appCall(&storage, &tmp, "sh172", "bypass", two_app_tools, &buffer);
            try std.testing.expect(try unit_calls.expireAppCall(&storage, (try waitUntil(&storage, call.action_id)).?, .{}));
            const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var view: TestingPage = undefined;
            view.open(&storage, next);
            defer view.close();
            var found = false;
            var position: u64 = 0;
            var out_buffer: [256]u8 = undefined;
            while (try view.nextEntry(position)) |entry| : (position = entry.position) {
                if (entry.kind != .tool_results) continue;
                while (try view.nextToolResult()) |result| {
                    const output = result.output orelse continue;
                    var out = std.Io.Writer.fixed(&out_buffer);
                    try shared_fixtures.readTestingContent(&view, output, &out);
                    if (std.mem.eql(u8, out.buffered(), app_wait_text)) found = true;
                }
            }
            try std.testing.expect(found);
        }
    }.run);
}

test "opening skips missing Session state when claiming app calls or scheduling their expiry" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var buffer: [128]u8 = undefined;
            const call = try appCall(&storage, &tmp, "missing-app", "bypass", two_app_tools, &buffer);
            const due = (try unit_calls.nextAppCallDue(&storage)).?;
            try store_testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{call.root});
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const handle = (app_call_domain.Claimant{ .instance = hostId(1), .line = 1 }).handle(1);
            try std.testing.expect(try storage.claimAppCall(call.root, &.{servedAsk()}, &handle, due - 1, .{}) == .idle);
            try std.testing.expectEqual(null, try unit_calls.nextAppCallDue(&storage));
            try std.testing.expect(!try unit_calls.expireAppCall(&storage, due, .{}));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "SH-170 an app call waits as a row until its wait limit, then resolves once as failed naming the wait" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var clock = std.testing.io.vtable.*;
            clock.now = appTime(10_999);
            try store_testing.testingStore(case, &storage, &tmp, .{ .userdata = std.testing.io.userdata, .vtable = &clock });
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const waits_before = storage.appCallWaits();
            const call = try appCall(&storage, &tmp, "sh170", "bypass", two_app_tools, &buffer);
            try std.testing.expect(storage.appCallWaits() != waits_before);
            const unresolved = "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL AND attempt_ordinal=0";
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, unresolved, .{call.action_id}));
            try std.testing.expectEqual(@as(u64, tool_record.default_app_wait_ms), try store_testing.queryU64(&storage, "SELECT app_wait_ms FROM action_operation WHERE action_id=?1", .{call.action_id}));
            const due = (try waitUntil(&storage, call.action_id)).?;
            try std.testing.expectEqual(10, try store_testing.queryU64(&storage, "SELECT decided_at FROM action_operation WHERE action_id=?1", .{call.action_id}));
            try std.testing.expectEqual(10_999 + tool_record.default_app_wait_ms, due);
            try std.testing.expectEqual(@as(?u64, due), try unit_calls.nextAppCallDue(&storage));
            try std.testing.expect(!try unit_calls.expireAppCall(&storage, due - 1, .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, unresolved, .{call.action_id}));
            try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
            try std.testing.expect(try unit_calls.expireAppCall(&storage, due, .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='failed'", .{call.action_id}));
            const api = @import("../../diagnostic_read.zig");
            var request: api.Request = .{};
            try request.session.set(call.root);
            var page: api.Page = undefined;
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(1, page.count);
            const row = page.rows[0];
            try std.testing.expectEqual(call.action_id, row.subject.action.id);
            try std.testing.expectEqual(.unattempted, row.subject.action.edge);
            try std.testing.expectEqual(0, row.subject.action.occurrence);
            try std.testing.expectEqual(.excluded, row.evidence.?.primary.effect);
            try resolutionText(&storage, call.action_id, app_wait_text);
            try std.testing.expectEqual(@as(?u64, null), try waitUntil(&storage, call.action_id));
            try std.testing.expectEqual(@as(?u64, null), try unit_calls.nextAppCallDue(&storage));
            try std.testing.expect(!try unit_calls.expireAppCall(&storage, due + 1, .{}));
        }
    }.run);
}

test "the lane timer passes an app call whose chat lost a row and expires the next wait" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            inline for (.{
                "DELETE FROM session WHERE session_ref=?1",
                "DELETE FROM session_state WHERE session_ref=?1",
                "DELETE FROM model_call WHERE session_ref=?1",
            }) |damage| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var buffers: [2][128]u8 = undefined;
                const orphan = try appCall(&storage, &tmp, "orphan-app", "bypass", two_app_tools, &buffers[0]);
                const healthy = try appCall(&storage, &tmp, "healthy-app", "bypass", two_app_tools, &buffers[1]);
                const latest = (try waitUntil(&storage, healthy.action_id)).?;
                session_facts.HeadOracle.damaged = orphan.root[0..change_ring.id_bytes].*;
                defer session_facts.HeadOracle.damaged = null;
                try store_testing.handDelete(&storage, damage, .{orphan.root});
                var unit: @import("../lane_unit.zig").Unit = .{ .lane = &storage.lanes()[0] };
                for (0..2) |_| {
                    try std.testing.expect(try unit.submit(.app_wait));
                    while (!unit.advance()) unit.awaitForTesting();
                    const due = (try unit.completion().app_wait) orelse break;
                    try std.testing.expect(try unit.submit(.{ .expire = .{ .now_ms = latest, .action_id = due.action_id, .faults = .{} } }));
                    while (!unit.advance()) unit.awaitForTesting();
                    _ = try unit.completion().expire;
                }
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='failed'", .{healthy.action_id}));
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "L1 T02b app call waits on every home expire once each through their home lane" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try appHomes(case, false);
        }
    }.run);
}

test "lane timer expires only the earliest local wait and rechecks the deadline" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try appHomes(case, true);
        }
    }.run);
}

fn appHomes(case: *store_testing.Case, units: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const count: u8 = @intCast(storage.lanes().len);
    var buffers: [store_core.compiled_lanes][128]u8 = undefined;
    var actions: [store_core.compiled_lanes]u64 = undefined;
    var latest: u64 = 0;
    for (0..count) |home| {
        var key_buffer: [32]u8 = undefined;
        const call = try appCallOn(&storage, &tmp, .{ .index = @intCast(home), .count = count }, try std.fmt.bufPrint(&key_buffer, "t02b-homes-{d}", .{home}), "bypass", two_app_tools, &buffers[home]);
        actions[home] = call.action_id;
        latest = @max(latest, (try waitUntil(&storage, call.action_id)).?);
    }
    var expired: u8 = 0;
    if (units) {
        for (0..count) |i| {
            const index = count - 1 - i;
            var unit: @import("../lane_unit.zig").Unit = .{ .lane = &storage.lanes()[index] };
            try std.testing.expect(try unit.submit(.app_wait));
            while (!unit.advance()) unit.awaitForTesting();
            const due = (try unit.completion().app_wait).?;
            try std.testing.expectEqual(actions[index], due.action_id);
            for ([_]u64{ due.wait_until - 1, due.wait_until, latest }, [_]bool{ false, true, false }) |now, expected| {
                try std.testing.expect(try unit.submit(.{ .expire = .{ .now_ms = now, .action_id = due.action_id, .faults = .{} } }));
                while (!unit.advance()) unit.awaitForTesting();
                const changed = try unit.completion().expire;
                try std.testing.expectEqual(expected, changed);
                if (changed) expired += 1;
            }
        }
    } else while (try unit_calls.expireAppCall(&storage, latest, .{})) {
        expired += 1;
    }
    try std.testing.expectEqual(count, expired);
    for (actions[0..count]) |action_id| {
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='failed'", .{action_id}));
    }
    try std.testing.expect(!try unit_calls.expireAppCall(&storage, latest + 1, .{}));
}

test "L1 T02b an app call claim for a chat on the last home is taken once" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const count: u8 = @intCast(storage.lanes().len);
            var first_buffer: [128]u8 = undefined;
            var last_buffer: [128]u8 = undefined;
            const first = try appCallOn(&storage, &tmp, .{ .index = 0, .count = count }, "t02b-first", "bypass", two_app_tools, &first_buffer);
            const last = try appCallOn(&storage, &tmp, .{ .index = count - 1, .count = count }, "t02b-last", "bypass", two_app_tools, &last_buffer);
            const now = @min((try waitUntil(&storage, first.action_id)).?, (try waitUntil(&storage, last.action_id)).?) - 1;
            const claimant: app_call_domain.Claimant = .{ .instance = hostId(1), .line = 1 };
            const one = claimant.handle(1);
            const two = claimant.handle(2);
            const three = claimant.handle(3);
            try std.testing.expectEqual(first.action_id, (try storage.claimAppCall(first.root, &.{servedAsk()}, &one, now, .{})).claimed.binding.action_id);
            try std.testing.expectEqual(last.action_id, (try storage.claimAppCall(last.root, &.{servedAsk()}, &two, now, .{})).claimed.binding.action_id);
            try std.testing.expect((try storage.claimAppCall(first.root, &.{servedAsk()}, &three, now, .{})) == .idle);
            try std.testing.expect((try storage.claimAppCall(last.root, &.{servedAsk()}, &three, now, .{})) == .idle);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, claimed_text, .{ first.action_id, @as([]const u8, &one) }));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, claimed_text, .{ last.action_id, @as([]const u8, &two) }));
        }
    }.run);
}

test "L1 S3e an app call's wait reaches the Host when its write publishes" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const waits_before = storage.appCallWaits();
            _ = try appCall(&storage, &tmp, "l1s3e", "bypass", two_app_tools, &buffer);
            try std.testing.expect(storage.appCallWaits() > waits_before);
        }
    }.run);
}

test "SH-190 an app call's wait is its frozen record's: a declared wait sets the limit and the text" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const declaration = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"},\"wait_ms\":90000}]";
            const call = try appCall(&storage, &tmp, "sh190", "bypass", declaration, &buffer);
            try std.testing.expectEqual(@as(u64, 90_000), try store_testing.queryU64(&storage, "SELECT app_wait_ms FROM action_operation WHERE action_id=?1", .{call.action_id}));
            try std.testing.expect(try unit_calls.expireAppCall(&storage, (try waitUntil(&storage, call.action_id)).?, .{}));
            try resolutionText(&storage, call.action_id, "No app claimed this call within 90 seconds.");
        }
    }.run);
}

test "SH-191 in ask mode an app call's wait starts when it is allowed, and a denied call never waits" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var clock = std.testing.io.vtable.*;
            clock.now = appTime(10_001);
            try store_testing.testingStore(case, &storage, &tmp, .{ .userdata = std.testing.io.userdata, .vtable = &clock });
            defer storage.close() catch unreachable;
            inline for (.{ protocol.PermissionDecision.allow_once, protocol.PermissionDecision.deny }, 0..) |decision, index| {
                var buffer: [128]u8 = undefined;
                var key_buffer: [32]u8 = undefined;
                const call = try appCall(&storage, &tmp, try std.fmt.bufPrint(&key_buffer, "sh191-{d}", .{index}), "ask", two_app_tools, &buffer);
                try std.testing.expectEqual(@as(?u64, null), try waitUntil(&storage, call.action_id));
                try std.testing.expectEqual(@as(?u64, null), try unit_calls.nextAppCallDue(&storage));
                try std.testing.expect(!try unit_calls.expireAppCall(&storage, std.math.maxInt(i64), .{}));
                const waits = storage.appCallWaits();
                var decide: protocol.PermissionDecisionCommand = .{ .action_id = call.action_id, .decision = decision };
                try decide.key.set(try std.fmt.bufPrint(&key_buffer, "sh191-decide-{d}", .{index}));
                try decide.session.set(call.root);
                try std.testing.expect(storage.decidePermission(&decide, .{}) == .accepted);
                switch (decision) {
                    .allow_once => {
                        try std.testing.expect(storage.appCallWaits() != waits);
                        const due = (try waitUntil(&storage, call.action_id)).?;
                        try std.testing.expectEqual(10, try store_testing.queryU64(&storage, "SELECT decided_at FROM action_operation WHERE action_id=?1", .{call.action_id}));
                        try std.testing.expectEqual(10_001 + tool_record.default_app_wait_ms, due);
                        try std.testing.expect(try unit_calls.expireAppCall(&storage, due, .{}));
                        try resolutionText(&storage, call.action_id, app_wait_text);
                    },
                    .deny => {
                        try std.testing.expectEqual(@as(?u64, null), try waitUntil(&storage, call.action_id));
                        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='denied'", .{call.action_id}));
                    },
                }
            }
        }
    }.run);
}

test "SH-192 a passed wait whose app call already resolved only ends, and a deleted Action takes its wait with it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const call = try appCall(&storage, &tmp, "sh192", "bypass", two_app_tools, &buffer);
            const due = (try waitUntil(&storage, call.action_id)).?;
            var stop: command_input.ActionStopCommand = .{ .action_id = call.action_id };
            try stop.key.set("sh192-stop");
            try stop.session.set(call.root);
            try std.testing.expect(storage.requestActionStop(&stop, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='cancelled'", .{call.action_id}));
            try std.testing.expect(try unit_calls.expireAppCall(&storage, due, .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='cancelled'", .{call.action_id}));
            try std.testing.expectEqual(@as(?u64, null), try waitUntil(&storage, call.action_id));
            try store_testing.exec(&storage, "UPDATE action_operation SET app_wait_until=5 WHERE action_id=?1", .{call.action_id});
            try std.testing.expectEqual(@as(?u64, 5), try unit_calls.nextAppCallDue(&storage));
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM action_operation WHERE action_id=?1", .{call.action_id});
            try std.testing.expectEqual(@as(?u64, null), try unit_calls.nextAppCallDue(&storage));
            try std.testing.expect(!try unit_calls.expireAppCall(&storage, 5, .{}));
        }
    }.run);
}

const lane_declaration = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}}]";
const LaneCase = struct { name: []const u8, refused: bool };
const lane_cases = [_]LaneCase{
    .{ .name = "start_agent", .refused = false },
    .{ .name = "ask", .refused = false },
    .{ .name = "nope", .refused = true },
};

test "SH-160 configure and start_agent resolve a lane's names alike: a Host tool and a lane app tool are accepted, an unknown name is refused" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var key_buffer: [96]u8 = undefined;
            var text_buffer: [256]u8 = undefined;
            for (lane_cases, 0..) |lane_case, index| {
                var create = try completeConfiguration(try std.fmt.bufPrint(&key_buffer, "sh160-root-{d}", .{index}), "", workspace, "model-a");
                declareAppTools(&create.configuration, lane_declaration);
                create.configuration.tools = try .of(&.{ "find_tools", "start_agent" });
                const root_reply = try storage.configure(&create, .{});
                try std.testing.expect(root_reply == .accepted);
                const root = root_reply.accepted.session.slice();
                var names: wire_request.ConfigureCommand = .{};
                try names.key.set(try std.fmt.bufPrint(&key_buffer, "sh160-names-{d}", .{index}));
                try names.session.set(root);
                names.configuration.tools = try .of(&.{ "ask", "find_tools", "start_agent" });
                try std.testing.expect((try storage.configure(&names, .{})) == .accepted);

                var child: wire_request.ConfigureCommand = .{};
                try child.key.set(try std.fmt.bufPrint(&key_buffer, "sh160-child-{d}", .{index}));
                child.configuration = try testingAgentSpec(&.{lane_case.name}, "ask");
                child.configuration.parent.state = .value;
                try child.configuration.parent.value.set(root);
                const configured = try storage.configure(&child, .{});
                if (lane_case.refused) {
                    try std.testing.expectEqual(protocol.ConfigurationRejection.unknown_tool, configured.rejected.code);
                } else try std.testing.expect(configured == .accepted);

                if (!lane_case.refused) continue;
                var start_root_command = try completeConfiguration(try std.fmt.bufPrint(&key_buffer, "sh160-start-root-{d}", .{index}), "", workspace, "model-a");
                declareAppTools(&start_root_command.configuration, lane_declaration);
                start_root_command.configuration.tools = try .of(&.{"start_agent"});
                const start_root_reply = try storage.configure(&start_root_command, .{});
                try std.testing.expect(start_root_reply == .accepted);
                const start_root = start_root_reply.accepted.session.slice();
                var file_buffer: [48]u8 = undefined;
                try submitTestMessage(&storage, &tmp, try std.fmt.bufPrint(&file_buffer, "sh160-file-{d}", .{index}), try std.fmt.bufPrint(&key_buffer, "sh160-message-{d}", .{index}), start_root, "start a child");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const call: TestingCall = .{ .item_id = "lane-call", .name = "start_agent", .encoded_call_id = "lane-call", .decoded_call_id = "lane-call", .encoded_arguments = "{}", .decoded_arguments = "{}" };
                try settleCallsForTesting(&storage, &tmp, model, try std.fmt.bufPrint(&key_buffer, "sh160-calls-{d}", .{index}), &.{call});
                const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                var spec = try testingAgentSpec(&.{lane_case.name}, "ask");
                const started = try storage.startAgent(action.binding, start_root, "read", true, &spec, null, .{});
                if (lane_case.refused) {
                    try std.testing.expectEqual(command_domain.AgentStart.failed, started);
                    const text = try std.fmt.bufPrint(&text_buffer, "spec.tools: {s} is not a known tool (unknown_tool). Nothing was started.", .{lane_case.name});
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='failed' AND c.digest=?2", .{ action.binding.action_id, store_testing.Blob{ .bytes = &protocol.contentDigest(text) } }));
                } else try std.testing.expectEqual(command_domain.AgentStart.started, started);
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "SH-173 an app tool never shares a name with a Host tool: a clashing declaration is refused by name, and a later Host tool takes the name in the offer" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);

            const clash = comptime testingHostToolRecords(&.{.{ .name = "ask", .owner = .mcp, .server = "notes", .description = "Saved tool", .input_schema = "{\"type\":\"object\"}" }});
            var clash_digests: [clash.len][32]u8 = undefined;
            for (&clash, &clash_digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            try opening.saveHostToolSet(&storage, &.{ .records = &clash, .digests = &clash_digests });
            var refused_create = try store_testing.completeConfiguration("sh173-clash", "", workspace, "model-a");
            declareAppTools(&refused_create.configuration, ask_app_tool);
            const before_clash = storage.testing_content_work.rounds;
            const refused = try storage.configure(&refused_create, .{});
            try std.testing.expectEqual(@as(u16, 3), storage.testing_content_work.rounds - before_clash);
            try std.testing.expectEqual(protocol.ConfigurationRejection.app_tool_host_clash, refused.rejected.code);

            try opening.saveHostToolSet(&storage, &tool_defs.built_in_tool_set);
            var buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "sh173-root", two_app_tools, &buffer);
            const first = try admitMessage(&storage, &tmp, "sh173-first", root);
            var before: Offered = undefined;
            try offerOf(&storage, first, &before);
            try std.testing.expectEqual(tool_record.Owner.app, before.owner("ask").?);
            try std.testing.expectEqual(tool_record.Owner.app, before.owner("other").?);

            var narrow_buffer: [128]u8 = undefined;
            const narrowed = try createRoot(&storage, "sh173-narrow", two_app_tools, &narrow_buffer);
            var names: wire_request.ConfigureCommand = .{};
            try names.key.set("sh173-narrow-names");
            try names.session.set(narrowed);
            names.configuration.tools = try .of(&.{ "ask", "find_tools" });
            try std.testing.expect((try storage.configure(&names, .{})) == .accepted);
            var narrow: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh173-narrow-first", narrowed), &narrow);
            try std.testing.expectEqual(tool_record.Owner.app, narrow.owner("ask").?);
            try std.testing.expect(narrow.owner("other") == null);

            const shadow = comptime testingHostToolRecords(&.{.{ .name = "other", .owner = .mcp, .server = "notes", .description = "Later tool", .input_schema = "{\"type\":\"object\"}" }});
            var shadow_digests: [shadow.len][32]u8 = undefined;
            for (&shadow, &shadow_digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            try opening.saveHostToolSet(&storage, &.{ .records = &shadow, .digests = &shadow_digests });
            var takes_name: wire_request.ConfigureCommand = .{};
            try takes_name.key.set("sh173-takes-name");
            try takes_name.session.set(root);
            takes_name.configuration.tools = try .of(&.{ "ask", "find_tools", "other" });
            try expectAccepted("takes_name", try storage.configure(&takes_name, .{}));
            const items = [_][]const u8{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"};
            try settleItemsForTesting(&storage, &tmp, first, &items, "answer");
            var after: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh173-second", root), &after);
            try std.testing.expectEqual(tool_record.Owner.mcp, after.owner("other").?);
            try std.testing.expectEqual(tool_record.Owner.app, after.owner("ask").?);
        }
    }.run);
}

test "SH-174 a request offers the Host's full tool set beside every app tool a lane declares, at the largest name sizes" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const tool_name = @import("../../tool_name.zig");
            const host_extras = comptime blk: {
                @setEvalBranchQuota(10_000_000);
                const count = tool_name.max_offered_tools - app_tools.max_records - tool_defs.built_in_tool_set.records.len;
                var records: [count]tool_defs.Record = undefined;
                var builtin_bytes: usize = 0;
                var builtin_count: usize = 0;
                for (tool_defs.built_in_tool_set.records) |record| {
                    builtin_bytes += record.name.len;
                    builtin_count += 1;
                }
                const bytes = protocol.max_tool_list_name_bytes - builtin_bytes - (builtin_count + count - 1);
                for (&records, 0..) |*record, index| {
                    const prefix = std.fmt.comptimePrint("stub{d:0>3}", .{index});
                    const length = bytes / records.len + @intFromBool(index < bytes % records.len);
                    const name = prefix ++ @as([length - prefix.len]u8, @splat('x'));
                    record.* = .{
                        .name = name,
                        .remote_name = name,
                        .owner = .mcp,
                        .server = "docs",
                        .description = "Read a page.",
                        .input_schema = "{\"type\":\"object\"}",
                    };
                }
                break :blk records;
            };
            const records = comptime testingHostToolRecords(&host_extras);
            const configured_names = comptime blk: {
                var names: [tool_defs.built_in_tool_set.records.len + host_extras.len][]const u8 = undefined;
                var at: usize = 0;
                for (tool_defs.built_in_tool_set.records) |record| {
                    names[at] = record.name;
                    at += 1;
                }
                for (host_extras) |record| {
                    names[at] = record.name;
                    at += 1;
                }
                break :blk names;
            };
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try opening.saveHostToolSet(&storage, &.{ .records = &records, .digests = &digests });

            var document: [app_tools.max_document_bytes]u8 = undefined;
            var configured: protocol.ToolsField = .{ .state = .value };
            for (configured_names) |name| try configured.insert(name);
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const near_limit_examples = 1226;
            var near = std.Io.Writer.fixed(&document);
            try near.writeAll("[{\"name\":\"large_app\",\"description\":\"Large.\",\"input_schema\":{\"type\":\"object\",\"examples\":[");
            for (0..near_limit_examples) |_| try near.writeAll("{\"x\":1},");
            try near.writeAll("{}]}}]");
            var large = try completeConfiguration("near-128", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            declareAppTools(&large.configuration, near.buffered());
            large.configuration.tools = configured;
            const accepted = try storage.configure(&large, .{});
            try std.testing.expect(accepted == .accepted);
            var covered = try completeConfiguration("covered-app", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            declareAppTools(&covered.configuration, ask_app_tool);
            covered.configuration.tools = try .of(&.{ "ask", "bash" });
            const before_covered = storage.testing_content_work.rounds;
            try std.testing.expect((try storage.configure(&covered, .{})) == .accepted);
            try std.testing.expectEqual(@as(u16, 7), storage.testing_content_work.rounds - before_covered);
            try covered.key.set("covered-miss");
            covered.configuration.tools = try .of(&.{ "ask", "no_such_tool" });
            const before_miss = storage.testing_content_work.rounds;
            try std.testing.expectEqual(protocol.ConfigurationRejection.unknown_tool, (try storage.configure(&covered, .{})).rejected.code);
            try std.testing.expectEqual(@as(u16, 3), storage.testing_content_work.rounds - before_miss);

            var writer = std.Io.Writer.fixed(&document);
            try writer.writeByte('[');
            for (0..app_tools.max_records) |index| {
                var name: [tool_name.max_bytes]u8 = @splat('x');
                _ = try std.fmt.bufPrint(&name, "app{d:0>2}", .{index});
                if (index != 0) try writer.writeByte(',');
                try writer.print("{{\"name\":\"{s}\",\"description\":\"App {d}.\",\"input_schema\":{{\"type\":\"object\"}}}}", .{ name[0..], index });
            }
            try writer.writeByte(']');

            var root_create = try completeConfiguration("sh174-root", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            declareAppTools(&root_create.configuration, writer.buffered());
            root_create.configuration.tools = configured;
            const before_create = storage.testing_content_work.rounds;
            const root_reply = try storage.configure(&root_create, .{});
            try std.testing.expectEqual(@as(u16, 8), storage.testing_content_work.rounds - before_create);
            try expectAccepted("root", root_reply);
            var root_buffer: [128]u8 = undefined;
            const root = keepRef(&root_buffer, root_reply.accepted.session.slice());
            var offered: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh174-first", root), &offered);
            try std.testing.expectEqual(@as(usize, tool_name.max_offered_tools), offered.count);
            var app_count: usize = 0;
            for (offered.owners[0..offered.count]) |kind| {
                if (kind == .app) app_count += 1;
            }
            try std.testing.expectEqual(@as(usize, app_tools.max_records), app_count);
            for (0..app_tools.max_records) |index| {
                var name: [tool_name.max_bytes]u8 = @splat('x');
                _ = try std.fmt.bufPrint(&name, "app{d:0>2}", .{index});
                try std.testing.expectEqual(tool_record.Owner.app, offered.owner(name[0..]).?);
            }
            try std.testing.expectEqual(tool_record.Owner.mcp, offered.owner(host_extras[host_extras.len - 1].name).?);
        }
    }.run);
}

const ask_and_other_declaration = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}},{\"name\":\"other\",\"description\":\"Other.\",\"input_schema\":{\"type\":\"object\"}}]";
const lookup_and_ask_declaration = "[{\"name\":\"lookup\",\"description\":\"App lookup.\",\"input_schema\":{\"type\":\"object\"}},{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}}]";

fn keepRef(buffer: []u8, ref: []const u8) []const u8 {
    @memcpy(buffer[0..ref.len], ref);
    return buffer[0..ref.len];
}

fn expectAccepted(step: []const u8, reply: anytype) !void {
    switch (reply) {
        .accepted => {},
        .rejected => |refused| try std.testing.expectEqualStrings(step, @tagName(refused.code)),
        else => return error.TestUnexpectedResult,
    }
}

test "retained lane tools follow the effective declaration on model and connection changes" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("retain-app", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            declareAppTools(&create.configuration, ask_only_declaration);
            create.configuration.tools = try .of(&.{ "ask", "find_tools" });
            const created = try storage.configure(&create, .{});
            try expectAccepted("create", created);
            const session = created.accepted.session;

            var model: wire_request.ConfigureCommand = .{ .session = session };
            try model.key.set("retain-model");
            model.configuration.model.state = .value;
            try model.configuration.model.value.set("model-b");
            try expectAccepted("model", try storage.configure(&model, .{}));

            var move: wire_request.ConfigureCommand = .{ .session = session };
            move.configuration.provider.state = .value;
            for ([_][]const u8{ "openai", "chatgpt", "codex" }) |provider| {
                try move.key.set(provider);
                try move.configuration.provider.value.set(provider);
                try expectAccepted(provider, try storage.configure(&move, .{}));
            }

            var clear: wire_request.ConfigureCommand = .{ .session = session };
            try clear.key.set("remove-ask");
            declareAppTools(&clear.configuration, "[]");
            try expectAccepted("clear declaration", try storage.configure(&clear, .{}));
            try model.key.set("same-format");
            try model.configuration.model.value.set("model-c");
            try expectAccepted("same format", try storage.configure(&model, .{}));
            try move.key.set("missing-ask");
            try move.configuration.provider.value.set("openai");
            const missing = try storage.configure(&move, .{});
            try std.testing.expectEqual(protocol.ConfigurationRejection.unknown_tool, missing.rejected.code);
        }
    }.run);
}

test "SH-175 a Host-shadowed app grant cannot widen to the rest of the serving lane" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try opening.saveHostToolSet(&storage, &tool_defs.built_in_tool_set);
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var refs: [4][128]u8 = undefined;

            var created = try completeConfiguration("sh175-create", "", workspace, "model-a");
            declareAppTools(&created.configuration, ask_and_other_declaration);
            created.configuration.tools = try .of(&.{ "ask", "find_tools" });
            const created_reply = try storage.configure(&created, .{});
            try expectAccepted("created", created_reply);
            const root = keepRef(&refs[0], created_reply.accepted.session.slice());

            var replace_other: wire_request.ConfigureCommand = .{};
            try replace_other.key.set("sh175-replace-other");
            try replace_other.session.set(root);
            declareAppTools(&replace_other.configuration, ask_only_declaration);
            replace_other.configuration.tools = try .of(&.{"other"});
            try std.testing.expectEqual(protocol.ConfigurationRejection.unknown_tool, (try storage.configure(&replace_other, .{})).rejected.code);
            var replace_ask: wire_request.ConfigureCommand = .{};
            try replace_ask.key.set("sh175-replace-ask");
            try replace_ask.session.set(root);
            declareAppTools(&replace_ask.configuration, ask_only_declaration);
            replace_ask.configuration.tools = try .of(&.{ "ask", "find_tools" });
            try expectAccepted("replace_ask", try storage.configure(&replace_ask, .{}));

            var clear: wire_request.ConfigureCommand = .{};
            try clear.key.set("sh175-clear");
            try clear.session.set(root);
            declareAppTools(&clear.configuration, "[]");
            clear.configuration.tools = try .of(&.{"ask"});
            try std.testing.expectEqual(protocol.ConfigurationRejection.unknown_tool, (try storage.configure(&clear, .{})).rejected.code);

            var omitted: wire_request.ConfigureCommand = .{};
            try omitted.key.set("sh175-omitted");
            try omitted.session.set(root);
            omitted.configuration.tools = try .of(&.{ "ask", "find_tools" });
            try expectAccepted("omitted", try storage.configure(&omitted, .{}));

            var shadowed = try completeConfiguration("sh175-shadowed", "", workspace, "model-a");
            declareAppTools(&shadowed.configuration, lookup_and_ask_declaration);
            shadowed.configuration.tools = try .of(&.{"lookup"});
            const shadowed_reply = try storage.configure(&shadowed, .{});
            try expectAccepted("shadowed", shadowed_reply);
            const shadow_root = keepRef(&refs[1], shadowed_reply.accepted.session.slice());
            const shadow = comptime testingHostToolRecords(&.{.{ .name = "lookup", .owner = .mcp, .server = "notes", .description = "Lookup.", .input_schema = "{\"type\":\"object\"}" }});
            var shadow_digests: [shadow.len][32]u8 = undefined;
            for (&shadow, &shadow_digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            try opening.saveHostToolSet(&storage, &.{ .records = &shadow, .digests = &shadow_digests });
            var clashing = try completeConfiguration("sh175-clash", "", workspace, "model-a");
            declareAppTools(&clashing.configuration, lookup_and_ask_declaration);
            clashing.configuration.tools = try .of(&.{"ask"});
            try std.testing.expectEqual(protocol.ConfigurationRejection.app_tool_host_clash, (try storage.configure(&clashing, .{})).rejected.code);

            var child_ask: wire_request.ConfigureCommand = .{};
            try child_ask.key.set("sh175-child-ask");
            child_ask.configuration = try testingAgentSpec(&.{"ask"}, "ask");
            child_ask.configuration.parent.state = .value;
            try child_ask.configuration.parent.value.set(shadow_root);
            var blocked: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "sh175-shadow-offer", shadow_root), &blocked);
            try std.testing.expect(blocked.owner("ask") == null);
            try std.testing.expectEqual(protocol.ConfigurationRejection.tools_not_in_parent, (try storage.configure(&child_ask, .{})).rejected.code);

            var subset_root_command = try completeConfiguration("sh175-subset-root", "", workspace, "model-a");
            declareAppTools(&subset_root_command.configuration, ask_and_other_declaration);
            subset_root_command.configuration.tools = try .of(&.{ "ask", "find_tools" });
            const subset_reply = try storage.configure(&subset_root_command, .{});
            try expectAccepted("subset", subset_reply);
            const subset_root = keepRef(&refs[2], subset_reply.accepted.session.slice());
            var child_other: wire_request.ConfigureCommand = .{};
            try child_other.key.set("sh175-child-other");
            child_other.configuration = try testingAgentSpec(&.{"other"}, "ask");
            child_other.configuration.parent.state = .value;
            try child_other.configuration.parent.value.set(subset_root);
            try std.testing.expectEqual(protocol.ConfigurationRejection.tools_not_in_parent, (try storage.configure(&child_other, .{})).rejected.code);
        }
    }.run);
}

const ask_only_declaration = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}}]";

test "SH-176 settlement classifies a call by its frozen offer's owner, and a Host tool present at admission shadows the app tool" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const mcp_ask = comptime testingHostToolRecords(&.{.{ .name = "ask", .owner = .mcp, .server = "notes", .description = "Ask.", .input_schema = "{\"type\":\"object\"}" }});
            var mcp_digests: [mcp_ask.len][32]u8 = undefined;
            for (&mcp_ask, &mcp_digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            var key_buffer: [96]u8 = undefined;
            var root_buffer: [128]u8 = undefined;
            for ([_]bool{ false, true }) |narrowed| {
                const tag = if (narrowed) "narrow" else "wide";
                try opening.saveHostToolSet(&storage, &tool_defs.built_in_tool_set);
                var create = try store_testing.completeConfiguration(try std.fmt.bufPrint(&key_buffer, "sh176-root-{s}", .{tag}), "", workspace, "model-a");
                declareAppTools(&create.configuration, two_app_tools);
                if (narrowed) create.configuration.tools = try .of(&.{ "ask", "find_tools" });
                const root_reply = try storage.configure(&create, .{});
                try expectAccepted("root", root_reply);
                const root = copyRef(&root_buffer, root_reply.accepted.session.slice());
                const binding = try admitMessage(&storage, &tmp, try std.fmt.bufPrint(&key_buffer, "sh176-in-flight-{s}", .{tag}), root);
                var admitted: Offered = undefined;
                try offerOf(&storage, binding, &admitted);
                try std.testing.expectEqual(tool_record.Owner.app, admitted.owner("ask").?);
                try opening.saveHostToolSet(&storage, &.{ .records = &mcp_ask, .digests = &mcp_digests });
                try settleCallsForTesting(&storage, &tmp, binding, try std.fmt.bufPrint(&key_buffer, "sh176-calls-{s}", .{tag}), &.{.{
                    .item_id = "item-1",
                    .name = "ask",
                    .encoded_call_id = "call-1",
                    .decoded_call_id = "call-1",
                    .encoded_arguments = "{}",
                    .decoded_arguments = "{}",
                }});
                const app_action = try store_testing.queryU64(&storage, "SELECT a.action_id FROM action_operation a WHERE a.app_wait_ms IS NOT NULL AND a.parent_operation_id=?1 AND a.resolution_code IS NULL", .{binding.operation_id});
                try std.testing.expect(try unit_calls.expireAppCall(&storage, (try waitUntil(&storage, app_action)).?, .{}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE parent_operation_id=?1 AND resolution_code='failed'", .{binding.operation_id}));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE parent_operation_id=?1 AND resolution_code IS NULL", .{binding.operation_id}));

                if (narrowed) {
                    var refresh: wire_request.ConfigureCommand = .{};
                    try refresh.key.set(try std.fmt.bufPrint(&key_buffer, "sh176-refresh-{s}", .{tag}));
                    try refresh.session.set(root);
                    refresh.configuration.tools = try .of(&.{ "ask", "find_tools" });
                    try expectAccepted("refresh", try storage.configure(&refresh, .{}));
                }
                const second = try admitMessage(&storage, &tmp, try std.fmt.bufPrint(&key_buffer, "sh176-second-{s}", .{tag}), root);
                var offered: Offered = undefined;
                try offerOf(&storage, second, &offered);
                if (narrowed) {
                    try std.testing.expectEqual(tool_record.Owner.mcp, offered.owner("ask").?);
                } else {
                    try std.testing.expect(offered.owner("ask") == null);
                }
            }
        }
    }.run);
}

const app_call_domain = @import("../domain/app_call.zig");
const app_call_steps = @import("../domain/app_call_steps.zig");
const session_facts = @import("../domain/session_facts.zig");

fn servedAsk() app_tools.Served {
    return app_tools.Served.of(&.{ .name = "ask", .owner = .app, .description = "Ask.", .input_schema = "{\"type\":\"object\"}" });
}

const claimed_text = "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL AND attempt_ordinal=1 AND sender_handle=?2";

test "scoped lookups claim the supported offer on the requested lane" {
    const scoped = @import("scoped_lookups.zig");
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var work: scoped.Work = .{};
            for (scoped.sizes) |size| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var buffer: [128]u8 = undefined;
                const call = try appCall(&storage, &tmp, "scoped-offer", "bypass", two_app_tools, &buffer);
                try scoped.otherLanes(&storage, size, call.root);
                try store_testing.exec(&storage, "UPDATE action_operation SET app_wait_ms=1000,app_wait_until=1000 WHERE action_id>100000", .{});
                const handle: [32]u8 = @splat('a');
                var counter: store_testing.ReadWork = .{};
                defer counter.cancel();
                try counter.begin(case, &storage);
                const claim = (try storage.claimAppCall(call.root, &.{servedAsk()}, &handle, 1, .{})).claimed;
                try work.check(try counter.finish());
                try std.testing.expectEqualStrings(call.root, &claim.binding.session);
                try std.testing.expectEqual(call.operation.turn_id, claim.binding.turn_id);
                try std.testing.expectEqual(call.operation.operation_id, claim.binding.parent_operation_id);
                try std.testing.expectEqual(call.action_id, claim.binding.action_id);
                try std.testing.expectEqualStrings("ask", claim.name.slice());
            }
        }
    }.run);
}

test "SH-193 a later matching call wins before a same-name mismatch is reported and left available" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "claim-order", two_app_tools, &buffer);
            const operation = try admitMessage(&storage, &tmp, "claim-order-message", root);
            try settleCallsForTesting(&storage, &tmp, operation, "claim-order-calls", &.{
                .{ .item_id = "earlier", .name = "ask", .encoded_call_id = "earlier", .decoded_call_id = "earlier", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                .{ .item_id = "later", .name = "other", .encoded_call_id = "later", .decoded_call_id = "later", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            });
            const served = [_]app_tools.Served{
                .of(&.{ .name = "ask", .owner = .app, .description = "Ask differently.", .input_schema = "{\"type\":\"object\"}" }),
                .of(&.{ .name = "other", .owner = .app, .description = "Other.", .input_schema = "{\"type\":\"object\"}" }),
            };
            const server = storage.appClaimant(1);
            const later = try storage.claimAppCall(root, &served, &server.handle(1), 0, .{});
            try std.testing.expect(later == .claimed);
            try std.testing.expectEqualStrings("other", later.claimed.name.slice());
            const next = try storage.claimAppCall(root, &served, &server.handle(2), 0, .{});
            try std.testing.expect(next == .mismatch);
            try std.testing.expectEqualStrings("ask", next.mismatch.slice());
            const earlier = (try storage.claimAppCall(root, &.{servedAsk()}, &storage.appClaimant(2).handle(1), 0, .{})).claimed;
            try std.testing.expectEqualStrings("ask", earlier.name.slice());
            try std.testing.expect(earlier.binding.action_id < later.claimed.binding.action_id);
        }
    }.run);
}

test "SH-193 the first claim of an offered app call wins, only for its record, and only its claimant's answer settles it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var clock = std.testing.io.vtable.*;
            clock.now = appTime(10_000);
            try store_testing.testingStore(case, &storage, &tmp, .{ .userdata = std.testing.io.userdata, .vtable = &clock });
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const call = try appCall(&storage, &tmp, "sh193", "bypass", two_app_tools, &buffer);
            const now = (try waitUntil(&storage, call.action_id)).? - 1;
            clock.now = appTime(909_999);
            const first = (app_call_domain.Claimant{ .instance = hostId(1), .line = 1 }).handle(1);
            const second = (app_call_domain.Claimant{ .instance = hostId(1), .line = 2 }).handle(1);
            const claimed = (try storage.claimAppCall(call.root, &.{servedAsk()}, &first, now, .{})).claimed;
            const binding = claimed.binding;
            try std.testing.expectEqual(call.action_id, binding.action_id);
            try std.testing.expectEqualStrings("ask", claimed.name.slice());
            const again = (try storage.claimAppCall(call.root, &.{servedAsk()}, &first, now, .{})).claimed;
            try std.testing.expectEqual(binding, again.binding);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, claimed_text, .{ call.action_id, @as([]const u8, &first) }));
            try std.testing.expect((try storage.claimAppCall(call.root, &.{servedAsk()}, &second, now, .{})) == .idle);
            try std.testing.expectEqual(binding, (try storage.heldAppCall(&first)).?.binding);
            try std.testing.expectEqual(@as(?app_call_steps.Claimed, null), try storage.heldAppCall(&second));
            try std.testing.expect((try storage.settleActionAttemptResult(binding, .succeeded, .{ .value = .{ .text = "answered" }, .claimant = &first }, .{})).kept);
            try std.testing.expectEqual(@as(?app_call_steps.Claimed, null), try storage.heldAppCall(&first));
            try resolutionText(&storage, call.action_id, "answered");
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='succeeded'", .{call.action_id}));
            try std.testing.expectError(error.StaleActionAttemptBinding, storage.settleActionAttemptResult(binding, .succeeded, .{ .value = .{ .text = "again" }, .claimant = &first }, .{}));
            try std.testing.expect(try unit_calls.expireAppCall(&storage, now + 1, .{}));
            try resolutionText(&storage, call.action_id, "answered");
            try std.testing.expect((try storage.admitNextModelAttempt(.{})) != null);
            var stopped_buffer: [128]u8 = undefined;
            const stopped = try appCall(&storage, &tmp, "sh193-stopped", "bypass", two_app_tools, &stopped_buffer);
            var stop = try shared_fixtures.completeSessionStop("sh193-stop", stopped.root);
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expect((try storage.claimAppCall(stopped.root, &.{servedAsk()}, &second, now, .{})) == .idle);
        }
    }.run);
}

test "SH-194 a claimed call ends indeterminate when its line closes, after a Host start, or at its wait; other lines' claims stay" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffers: [4][128]u8 = undefined;
            const keys = [_][]const u8{ "sh194-line", "sh194-other", "sh194-start", "sh194-wait" };
            var calls: [4]@typeInfo(@typeInfo(@TypeOf(appCall)).@"fn".return_type.?).error_union.payload = undefined;
            for (keys, &calls, &buffers) |key, *call, *buffer| call.* = try appCall(&storage, &tmp, key, "bypass", two_app_tools, buffer);
            const now = (try waitUntil(&storage, calls[0].action_id)).? - 1;
            const live: app_call_domain.Claimant = .{ .instance = hostId(7), .line = 1 };
            const neighbour: app_call_domain.Claimant = .{ .instance = hostId(7), .line = 2 };
            const gone: app_call_domain.Claimant = .{ .instance = hostId(6), .line = 1 };
            const handles = [_][32]u8{ live.handle(1), neighbour.handle(1), gone.handle(1), neighbour.handle(2) };
            for (calls, handles) |call, handle| try std.testing.expectEqual(call.action_id, (try storage.claimAppCall(call.root, &.{servedAsk()}, &handle, now, .{})).claimed.binding.action_id);
            storage.instance[0..4].* = .{ 0, 0, 0, 7 };
            const OnlyLineTwo = struct {
                fn contains(_: *const anyopaque, line: u64) bool {
                    return line == 2;
                }
            };
            const open: app_call_domain.OpenLine = .{ .context = &storage, .contains = OnlyLineTwo.contains };
            var unit: @import("../lane_unit.zig").Unit = .{ .lane = &storage.lanes()[0] };
            try std.testing.expect(try unit.submit(.{ .cut_off = open }));
            while (!unit.advance()) unit.awaitForTesting();
            try std.testing.expect(try unit.completion().cut_off);
            try std.testing.expect(!try storage.cutOffAppCall(open));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='indeterminate'", .{calls[0].action_id}));
            try resolutionText(&storage, calls[0].action_id, app_call_domain.cut_off_text);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, claimed_text, .{ calls[1].action_id, @as([]const u8, &handles[1]) }));
            try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
            try std.testing.expect(!try storage.recoverOneUncertainAction(.empty()));
            try resolutionText(&storage, calls[2].action_id, tool_record.Runner.app.indeterminateText());
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, claimed_text, .{ calls[1].action_id, @as([]const u8, &handles[1]) }));
            const due = (try waitUntil(&storage, calls[3].action_id)).?;
            while (try unit_calls.expireAppCall(&storage, due, .{})) {}
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='indeterminate'", .{calls[3].action_id}));
            try resolutionText(&storage, calls[3].action_id, "The app claimed this call but did not answer within 15 minutes.");
            try resolutionText(&storage, calls[1].action_id, "The app claimed this call but did not answer within 15 minutes.");
            try std.testing.expectEqual(@as(?u64, null), try unit_calls.nextAppCallDue(&storage));
        }
    }.run);
}

test "client cut-off skips a damaged Session and recovers closed Line claims once in order" {
    try store_testing.forEachEngineWith(.{Cutoff.client}, Cutoff.run);
}

test "Home cut-off skips a damaged Session and recovers closed Line claims once in order" {
    try store_testing.forEachEngineWith(.{Cutoff.timer}, Cutoff.run);
}

test "client cut-off yields to a second Session between pages without growing request memory" {
    try store_testing.forEachEngine(struct {
        fn open(_: *const anyopaque, line: u64) bool {
            return line == 1;
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffers: [2][128]u8 = undefined;
            const root = try createRoot(&storage, "open-page", two_app_tools, &buffers[0]);
            const operation = try admitMessage(&storage, &tmp, "open-page-message", root);
            const width = @import("../domain/action.zig").RecoveryPage.width;
            var ids: [width][16]u8 = undefined;
            var calls: [width]TestingCall = undefined;
            for (&calls, &ids, 0..) |*call, *buffer, index| {
                const id = try std.fmt.bufPrint(buffer, "call-{d}", .{index});
                call.* = .{ .item_id = id, .name = "ask", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "{}", .decoded_arguments = "{}" };
            }
            try settleCallsForTesting(&storage, &tmp, operation, "open-page-calls", &calls);
            const last = try appCall(&storage, &tmp, "closed-page", "bypass", two_app_tools, &buffers[1]);
            const live = storage.appClaimant(1);
            for (1..width + 1) |ordinal| {
                const handle = live.handle(ordinal);
                const claim = (try storage.claimAppCall(root, &.{servedAsk()}, &handle, 0, .{})).claimed;
                try std.testing.expect(claim.binding.action_id < last.action_id);
            }
            const closed = storage.appClaimant(2).handle(1);
            try std.testing.expectEqual(last.action_id, (try storage.claimAppCall(last.root, &.{servedAsk()}, &closed, 0, .{})).claimed.binding.action_id);
            {
                var wake = try @import("../../DispatchWake.zig").init();
                defer wake.deinit();
                var unit: Cutoff.Unit = .{ .lane = &storage.lanes()[0] };
                unit.attach(wake.sender());
                var scan: Cutoff.Request = .{ .store = &storage, .fixture = true, .memory = .init(std.testing.allocator), .wake = .{ .context = &wake, .notify = Cutoff.notify } };
                defer scan.deinit();
                var read: Cutoff.Request = .{ .store = &storage, .fixture = true, .memory = .init(std.testing.allocator), .wake = scan.wake };
                defer read.deinit();
                defer {
                    unit.stop();
                    unit.detach();
                }
                try scan.submit(.{ .cut_off = .{ .context = &storage, .contains = open } });
                const held = scan.memory.queryCapacity();
                try read.submit(.{ .held = &closed });
                try std.testing.expect(unit.receive(true));
                unit.settleForTesting();
                try std.testing.expect(try scan.collect() == .redirected);
                try std.testing.expect(unit.receive(true));
                unit.settleForTesting();
                try std.testing.expect(read.state() == .returned and scan.state() == .waiting);
                try std.testing.expectEqual(last.action_id, (try read.collect()).held_call.?.binding.action_id);
                try std.testing.expect(unit.receive(false));
                unit.settleForTesting();
                try std.testing.expect((try scan.collect()).app_cutoff);
                try std.testing.expectEqual(held, scan.memory.queryCapacity());
            }
            try resolutionText(&storage, last.action_id, app_call_domain.cut_off_text);
        }
    }.run);
}

const Cutoff = enum {
    client,
    timer,

    const Request = @import("../client_request.zig");
    const Unit = @import("../lane_unit.zig").Unit;

    fn notify(_: *anyopaque) void {}

    fn send(request: *Request, units: []Unit, task: Request.Action) !Request.Result {
        try request.submit(task);
        for (0..8) |_| {
            for (units) |*unit| {
                if (!unit.receive(false)) continue;
                unit.settleForTesting();
                try std.testing.expect(unit.completion() == .client);
                break;
            } else return error.TestUnexpectedResult;
            const result = try request.collect();
            if (result != .redirected) return result;
        }
        return error.CutoffDidNotFinish;
    }

    fn scan(driver: Cutoff, request: *Request, units: []Unit) !bool {
        const closed: app_call_domain.OpenLine = .{ .context = request, .contains = noAppLines };
        if (driver == .client) return (try send(request, units, .{ .cut_off = closed })).app_cutoff;
        const home = &units[units.len - 1];
        try std.testing.expect(try home.submit(.{ .cut_off = closed }));
        while (!home.advance()) home.awaitForTesting();
        return home.completion().cut_off;
    }

    fn check(storage: *Store, broken: u64, resolved: u64, safe: u64) !u64 {
        try std.testing.expect(!storage.isFenced());
        try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL", .{broken}));
        try std.testing.expectEqual(1, try store_testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND attempt_ordinal=1 AND resolution_code='indeterminate'", .{resolved}));
        try resolutionText(storage, resolved, app_call_domain.cut_off_text);
        try std.testing.expectEqual(1, try store_testing.queryU64(storage, offered_again_text, .{safe}));
        try std.testing.expectEqual(0, try store_testing.queryU64(storage, "SELECT app_restarts_left FROM action_operation WHERE action_id=?1", .{safe}));
        return store_testing.queryU64(storage, "SELECT acceptance_position FROM action_operation WHERE action_id=?1", .{resolved});
    }

    fn run(driver: Cutoff, case: *store_testing.Case) !void {
        try driver.withDamage(case, "DELETE FROM turn WHERE session_ref=?1");
        if (driver == .client) try driver.withDamage(case, "UPDATE model_call SET turn_id=0 WHERE session_ref=?1");
    }

    fn withDamage(driver: Cutoff, case: *store_testing.Case, comptime damage: [:0]const u8) !void {
        errdefer std.debug.print("damage: {s}\n", .{damage});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        defer session_facts.HeadOracle.damaged = null;
        const broken_id, const resolved_id, const safe_id, const saved = initial: {
            try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const count: u8 = @intCast(storage.lanes().len);
            const home: Home = .{ .index = count - 1, .count = count };
            const next: Home = .{ .index = if (driver == .client) 0 else home.index, .count = count };
            var buffers: [3][128]u8 = undefined;
            const damaged = try appCallOn(&storage, &tmp, home, "broken-turn", "bypass", two_app_tools, &buffers[0]);
            const healthy = try appCallOn(&storage, &tmp, next, "next-claim", "bypass", two_app_tools, &buffers[1]);
            const safe = try appCallOn(&storage, &tmp, next, "safe-claim", "bypass", safe_ask_tool, &buffers[2]);
            try std.testing.expect(damaged.action_id < healthy.action_id and healthy.action_id < safe.action_id);
            const line = storage.appClaimant(1);
            for ([_]AppCall{ damaged, healthy, safe }, 1..) |call, ordinal| {
                const handle = line.handle(ordinal);
                const now = (try waitUntil(&storage, call.action_id)).? - 1;
                const served = if (call.action_id == safe.action_id) servedSafeAsk() else servedAsk();
                try std.testing.expectEqual(call.action_id, (try storage.claimAppCall(call.root, &.{served}, &handle, now, .{})).claimed.binding.action_id);
            }
            session_facts.HeadOracle.damaged = damaged.operation.session;
            try store_testing.handDelete(&storage, damage, .{damaged.root});
            {
                var wake = try @import("../../DispatchWake.zig").init();
                defer wake.deinit();
                const units = try std.testing.allocator.alloc(Unit, count);
                defer std.testing.allocator.free(units);
                for (storage.lanes(), units) |*lane, *unit| {
                    unit.init(lane);
                    unit.attach(wake.sender());
                }
                var request: Request = .{ .store = &storage, .fixture = true, .memory = .init(std.testing.allocator), .wake = .{ .context = &wake, .notify = notify } };
                defer request.deinit();
                defer for (units) |*unit| {
                    unit.stop();
                    unit.detach();
                };
                try std.testing.expect(try driver.scan(&request, units));
                const third = line.handle(3);
                const held = (try send(&request, units, .{ .held = &third })).held_call;
                try std.testing.expectEqual(safe.action_id, held.?.binding.action_id);
                try std.testing.expect(try driver.scan(&request, units));
                try std.testing.expect(!try driver.scan(&request, units));
            }
            try std.testing.expect(storage.leavesOut(&damaged.operation.session));
            try std.testing.expect(!storage.leavesOut(&healthy.operation.session));
            try std.testing.expect(!storage.leavesOut(&safe.operation.session));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, claimed_text, .{ damaged.action_id, @as([]const u8, &line.handle(1)) }));
            const position = try check(&storage, damaged.action_id, healthy.action_id, safe.action_id);
            break :initial .{ damaged.action_id, healthy.action_id, safe.action_id, position };
        };
        try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        for (storage.lanes()) |*lane| {
            var unit: Unit = .{ .lane = lane };
            while (try unit.submit(.{ .recover = .{ .actions = .empty(), .models = .empty() } })) {
                while (!unit.advance()) unit.awaitForTesting();
                _ = try unit.completion().recovery;
            }
            try std.testing.expect(!unit.discovering());
        }
        try std.testing.expectEqual(saved, try check(&storage, broken_id, resolved_id, safe_id));
    }
};

const safe_ask_tool = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"},\"replay\":\"safe\",\"restart_limit\":1}]";

fn hostId(number: u8) [16]u8 {
    return .{ 0, 0, 0, number } ++ @as([12]u8, @splat(0));
}

fn servedSafeAsk() app_tools.Served {
    return app_tools.Served.of(&.{ .name = "ask", .owner = .app, .description = "Ask.", .input_schema = "{\"type\":\"object\"}", .app = .{ .replay = .safe, .restart_limit = 1 } });
}

const offered_again_text = "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL AND attempt_ordinal=0 AND sender_handle IS NULL";

fn appTime(comptime ms: u64) @TypeOf(std.testing.io.vtable.now) {
    return struct {
        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock != .real) return std.testing.io.vtable.now(userdata, clock);
            return .fromNanoseconds(ms * std.time.ns_per_ms);
        }
    }.now;
}

fn noAppLines(_: *const anyopaque, _: u64) bool {
    return false;
}

test "an app wait lasts the full declared duration from authorization and each safe restart" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var clock = std.testing.io.vtable.*;
            clock.now = appTime(10_001);
            try store_testing.testingStore(case, &storage, &tmp, .{ .userdata = std.testing.io.userdata, .vtable = &clock });
            defer storage.close() catch unreachable;
            const declaration = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"},\"replay\":\"safe\",\"restart_limit\":1,\"wait_ms\":1000}]";
            const served = app_tools.Served.of(&.{ .name = "ask", .owner = .app, .description = "Ask.", .input_schema = "{\"type\":\"object\"}", .app = .{ .replay = .safe, .restart_limit = 1, .wait_ms = 1000 } });
            for ([_][]const u8{ "bypass", "ask" }, 0..) |mode, i| {
                var buffer: [128]u8 = undefined;
                clock.now = appTime(10_001);
                const call = try appCall(&storage, &tmp, mode, mode, declaration, &buffer);
                if (i == 1) {
                    try std.testing.expectEqual(null, try unit_calls.nextAppCallDue(&storage));
                    clock.now = appTime(10_999);
                    var decide: protocol.PermissionDecisionCommand = .{ .action_id = call.action_id, .decision = .allow_once };
                    try decide.key.set("app-wait-allow");
                    try decide.session.set(call.root);
                    try std.testing.expect(storage.decidePermission(&decide, .{}) == .accepted);
                }
                const due: u64 = if (i == 0) 11_001 else 11_999;
                try std.testing.expectEqual(due, (try unit_calls.nextAppCallDue(&storage)).?);
                const first = storage.appClaimant(1).handle(i + 1);
                try std.testing.expect((try storage.claimAppCall(call.root, &.{served}, &first, due - 1, .{})) == .claimed);
                clock.now = if (i == 0) appTime(11_000) else appTime(11_998);
                try std.testing.expect(try storage.cutOffAppCall(.{ .context = &storage, .contains = noAppLines }));
                const restarted: u64 = if (i == 0) 12_000 else 12_998;
                try std.testing.expectEqual(restarted, (try unit_calls.nextAppCallDue(&storage)).?);
                const next = storage.appClaimant(2).handle(i + 1);
                try std.testing.expect((try storage.claimAppCall(call.root, &.{served}, &next, restarted - 1, .{})) == .claimed);
                try std.testing.expect(!try unit_calls.expireAppCall(&storage, restarted - 1, .{}));
                try std.testing.expect(try unit_calls.expireAppCall(&storage, restarted, .{}));
                try resolutionText(&storage, call.action_id, "The app claimed this call but did not answer within 1 second.");
            }
        }
    }.run);
}

test "a spent app claim cannot take the next call or send it old output" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ true, false }) |expire| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                var clock = std.testing.io.vtable.*;
                clock.now = appTime(10_000);
                try store_testing.testingStore(case, &storage, &tmp, .{ .userdata = std.testing.io.userdata, .vtable = &clock });
                var opened = true;
                defer if (opened) storage.close() catch unreachable;
                var buffer: [128]u8 = undefined;
                const call = try appCall(&storage, &tmp, "spent-claim", "bypass", ask_only_declaration, &buffer);
                const line = storage.appClaimant(1);
                const old = line.handle(1);
                const next = line.handle(2);
                const served = [_]app_tools.Served{servedAsk()};
                const first = (try storage.claimAppCall(call.root, &served, &old, 10_000, .{})).claimed.binding;
                var receipt = (try unit_calls.publishActionValue(&storage, &old, "key", "first")).accepted;
                try std.testing.expect(!receipt.replayed and receipt.action_id == first.action_id);
                receipt.replayed = true;
                if (expire) {
                    clock.now = appTime(910_000);
                    try std.testing.expect(try unit_calls.expireAppCall(&storage, 910_000, .{}));
                } else {
                    try std.testing.expect((try storage.settleActionAttemptResult(first, .succeeded, .{ .value = .{ .text = "answered" }, .claimant = &old }, .{})).kept);
                }
                const operation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCallsForTesting(&storage, &tmp, operation, "next-call", &.{membershipCall("ask")});
                const now: u64 = @intCast(try store_core.readUnixMilliseconds(storage.io));
                try std.testing.expect((try storage.claimAppCall(call.root, &served, &old, now, .{})) == .idle);
                const second = (try storage.claimAppCall(call.root, &served, &next, now, .{})).claimed.binding;
                try std.testing.expectEqual(operation.operation_id, second.parent_operation_id);
                try std.testing.expect((try storage.heldAppCall(&old)) == null);
                try std.testing.expectError(error.StaleActionAttemptBinding, storage.settleActionAttemptResult(second, .succeeded, .{ .value = .{ .text = "late" }, .claimant = &old }, .{}));
                try std.testing.expectEqual(.resolved, (try unit_calls.publishActionValue(&storage, &old, "late", "too late")).refused);
                const fresh = (try unit_calls.publishActionValue(&storage, &next, "key", "second")).accepted;
                try std.testing.expect(!fresh.replayed and fresh.action_id == second.action_id and fresh.ordinal == 1);
                try std.testing.expectEqual(receipt, (try unit_calls.publishActionValue(&storage, &old, "key", "first")).accepted);
                try std.testing.expectEqual(.conflict, (try unit_calls.publishActionValue(&storage, &old, "key", "different")).refused);
                try std.testing.expect((try storage.settleActionAttemptResult(second, .succeeded, .{ .value = .{ .text = "done" }, .claimant = &next }, .{})).kept);
                try resolutionText(&storage, first.action_id, if (expire) "The app claimed this call but did not answer within 15 minutes." else "answered");
                try resolutionText(&storage, second.action_id, "done");

                try storage.close();
                opened = false;
                try store_testing.testingStore(case, &storage, &tmp, .{ .userdata = std.testing.io.userdata, .vtable = &clock });
                opened = true;
                try std.testing.expectEqual(.unknown_handle, (try unit_calls.publishActionValue(&storage, &old, "new", "after reopen")).refused);
                try std.testing.expectEqual(receipt, (try unit_calls.publishActionValue(&storage, &old, "key", "first")).accepted);
                try std.testing.expectEqual(.conflict, (try unit_calls.publishActionValue(&storage, &old, "key", "different")).refused);
            }
        }
    }.run);
}

test "checking closed Lines ignores the history of spent app claims" {
    try store_testing.forEachEngine(struct {
        fn open(_: *const anyopaque, line: u64) bool {
            return line == 1;
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const call = try appCall(&storage, &tmp, "history", "bypass", ask_only_declaration, &buffer);
            const line = storage.appClaimant(1);
            var work: @import("scoped_lookups.zig").Work = .{};
            for (0..33) |i| {
                if (i != 0) {
                    const operation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try settleCallsForTesting(&storage, &tmp, operation, "next-call", &.{membershipCall("ask")});
                }
                const handle = line.handle(i + 1);
                const claimed = (try storage.claimAppCall(call.root, &.{servedAsk()}, &handle, 0, .{})).claimed;
                if (i == 0 or i == 32) {
                    var counter: store_testing.ReadWork = .{};
                    try counter.begin(case, &storage);
                    defer counter.cancel();
                    try std.testing.expect(!try storage.cutOffAppCall(.{ .context = &storage, .contains = open }));
                    try work.check(try counter.finish());
                }
                try std.testing.expect((try storage.settleActionAttemptResult(claimed.binding, .succeeded, .{ .value = .{ .text = "done" }, .claimant = &handle }, .{})).kept);
            }
        }
    }.run);
}

test "the app wait deadline rejects fresh background progress but preserves receipts before and after expiry" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var clock = std.testing.io.vtable.*;
            clock.now = appTime(10_000);
            try store_testing.testingStore(case, &storage, &tmp, .{ .userdata = std.testing.io.userdata, .vtable = &clock });
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const call = try appCall(&storage, &tmp, "deadline", "bypass", ask_only_declaration, &buffer);
            const handle = storage.appClaimant(1).handle(1);
            const claimed = (try storage.claimAppCall(call.root, &.{servedAsk()}, &handle, 10_000, .{})).claimed;
            try std.testing.expect(storage.backgroundAction(.{ .live_action = .{ .session = claimed.binding.session, .action_id = call.action_id } }, .{}) == .accepted);
            clock.now = appTime(909_999);
            var receipt = (try unit_calls.publishActionValue(&storage, &handle, "key", "accepted")).accepted;
            try std.testing.expect(!receipt.replayed and receipt.admission_id != null);
            receipt.replayed = true;
            clock.now = appTime(910_000);
            for ([_]bool{ false, true }) |expired| {
                if (expired) try std.testing.expect(try unit_calls.expireAppCall(&storage, 910_000, .{}));
                try std.testing.expectEqual(receipt, (try unit_calls.publishActionValue(&storage, &handle, "key", "accepted")).accepted);
                try std.testing.expectEqual(.conflict, (try unit_calls.publishActionValue(&storage, &handle, "key", "different")).refused);
                const fresh = try unit_calls.publishActionValue(&storage, &handle, "fresh", "too late");
                try std.testing.expect(fresh == .refused and fresh.refused == .resolved);
                try std.testing.expect((try storage.claimAppCall(call.root, &.{servedAsk()}, &handle, 910_000, .{})) == .idle);
            }
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value WHERE action_id=?1", .{call.action_id}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE source_kind=4", .{}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE source_action_id=?1", .{call.action_id}));
        }
    }.run);
}

test "an app wait that has elapsed is final whether answer, cutoff, Host recovery or timer runs first" {
    try store_testing.forEachEngine(struct {
        const First = enum { answer, cutoff, recovery, timer };

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var clock = std.testing.io.vtable.*;
            clock.now = appTime(10_000);
            try store_testing.testingStore(case, &storage, &tmp, .{ .userdata = std.testing.io.userdata, .vtable = &clock });
            defer storage.close() catch unreachable;
            const closed: app_call_domain.OpenLine = .{ .context = &storage, .contains = noAppLines };
            const cases = [_]struct { now: @TypeOf(clock.now), stopped: bool = false }{
                .{ .now = appTime(910_000) },
                .{ .now = appTime(910_001) },
                .{ .now = appTime(910_000), .stopped = true },
            };
            for (cases, 0..) |row, i| for (std.enums.values(First)) |first| {
                var key: [32]u8 = undefined;
                var buffer: [128]u8 = undefined;
                clock.now = appTime(10_000);
                const call = try appCall(&storage, &tmp, try std.fmt.bufPrint(&key, "due-{s}-{d}", .{ @tagName(first), i }), "bypass", safe_ask_tool, &buffer);
                const handle = storage.appClaimant(1).handle(call.action_id);
                const binding = (try storage.claimAppCall(call.root, &.{servedSafeAsk()}, &handle, 909_999, .{})).claimed.binding;
                if (row.stopped) {
                    var stop: command_input.ActionStopCommand = .{ .action_id = call.action_id };
                    try stop.key.set(try std.fmt.bufPrint(&key, "stop-{s}", .{@tagName(first)}));
                    try stop.session.set(call.root);
                    try std.testing.expect(storage.requestActionStop(&stop, .{}) == .accepted);
                }
                clock.now = row.now;
                const now: u64 = @intCast(try store_core.readUnixMilliseconds(storage.io));
                const answer: Store.AttemptResult = .{ .value = .{ .text = "late" }, .claimant = &handle };
                switch (first) {
                    .answer => try std.testing.expect(!(try storage.settleActionAttemptResult(binding, .succeeded, answer, .{})).kept),
                    .cutoff => try std.testing.expect(try storage.cutOffAppCall(closed)),
                    .recovery => {
                        storage.instance[0] ^= 1;
                        try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
                    },
                    .timer => try std.testing.expect(try unit_calls.expireAppCall(&storage, now, .{})),
                }
                try std.testing.expect(!try unit_calls.expireAppCall(&storage, now, .{}));
                try std.testing.expect(!try storage.cutOffAppCall(closed));
                try std.testing.expectError(error.StaleActionAttemptBinding, storage.settleActionAttemptResult(binding, .succeeded, answer, .{}));
                const next = storage.appClaimant(2).handle(call.action_id);
                try std.testing.expect((try storage.claimAppCall(call.root, &.{servedSafeAsk()}, &next, now, .{})) == .idle);
                try std.testing.expectEqual(null, try unit_calls.nextAppCallDue(&storage));
                try store_testing.expectActionEvidence(&storage, call.root, call.action_id, .attempted, .{ .primary = .{ .cause = .interrupted, .effect = .possible } });
                if (row.stopped) {
                    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='cancelled'", .{call.action_id}));
                    try resolutionText(&storage, call.action_id, "Action was stopped.");
                } else {
                    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='indeterminate'", .{call.action_id}));
                    try resolutionText(&storage, call.action_id, "The app claimed this call but did not answer within 15 minutes.");
                }
            };
        }
    }.run);
}

test "SH-195 a cut-off safe call is offered again under its id while it has restarts left, then fails at its limit; a stopped one is not" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var clock = std.testing.io.vtable.*;
            clock.now = appTime(10_000);
            try store_testing.testingStore(case, &storage, &tmp, .{ .userdata = std.testing.io.userdata, .vtable = &clock });
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const call = try appCall(&storage, &tmp, "sh195", "bypass", safe_ask_tool, &buffer);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT app_restarts_left FROM action_operation WHERE action_id=?1", .{call.action_id}));
            const now = (try waitUntil(&storage, call.action_id)).? - 1;
            clock.now = appTime(909_999);
            storage.instance[0..4].* = .{ 0, 0, 0, 7 };
            const first = (app_call_domain.Claimant{ .instance = hostId(7), .line = 1 }).handle(1);
            const second = (app_call_domain.Claimant{ .instance = hostId(7), .line = 2 }).handle(1);
            const binding = (try storage.claimAppCall(call.root, &.{servedSafeAsk()}, &first, now, .{})).claimed.binding;
            try std.testing.expect(try storage.cutOffAppCall(.{ .context = &storage, .contains = noAppLines }));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, offered_again_text, .{call.action_id}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT app_restarts_left FROM action_operation WHERE action_id=?1", .{call.action_id}));
            try std.testing.expect((try waitUntil(&storage, call.action_id)) != null);
            try std.testing.expectError(error.StaleActionAttemptBinding, storage.settleActionAttemptResult(binding, .succeeded, .{ .value = .{ .text = "late" }, .claimant = &first }, .{}));
            try std.testing.expectEqual(call.action_id, (try storage.claimAppCall(call.root, &.{servedSafeAsk()}, &second, now, .{})).claimed.binding.action_id);
            storage.instance[0..4].* = .{ 0, 0, 0, 8 };
            try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
            try std.testing.expect(!try storage.recoverOneUncertainAction(.empty()));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='failed'", .{call.action_id}));
            try resolutionText(&storage, call.action_id, app_call_domain.restart_limit_text);
            const api = @import("../../diagnostic_read.zig");
            var request: api.Request = .{};
            try request.session.set(call.root);
            for (1..3) |occurrence| {
                request.selector = .{ .one = .{ .action = .{ .id = call.action_id, .occurrence = occurrence, .edge = .attempted } } };
                var page: api.Page = undefined;
                try storage.readDiagnostics(&request, &page);
                try std.testing.expectEqual(1, page.count);
                try std.testing.expect(page.rows[0].evidence.?.primary.cause == .interrupted);
                try std.testing.expectEqual(.possible, page.rows[0].evidence.?.primary.effect);
            }

            var stopped_buffer: [128]u8 = undefined;
            const stopped = try appCall(&storage, &tmp, "sh195-stopped", "bypass", safe_ask_tool, &stopped_buffer);
            const held = (app_call_domain.Claimant{ .instance = hostId(8), .line = 3 }).handle(1);
            _ = (try storage.claimAppCall(stopped.root, &.{servedSafeAsk()}, &held, now, .{})).claimed;
            var stop = try shared_fixtures.completeSessionStop("sh195-stop", stopped.root);
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expect(try storage.cutOffAppCall(.{ .context = &storage, .contains = noAppLines }));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, offered_again_text, .{stopped.action_id}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NOT NULL", .{stopped.action_id}));
        }
    }.run);
}

test "a claim whose line closed while it waited leaves the call and its restarts to the next line" {
    try store_testing.forEachEngine(struct {
        const Request = @import("../client_request.zig");
        const Unit = @import("../lane_unit.zig").Unit;

        const OnlyLineTwo = struct {
            fn contains(_: *const anyopaque, line: u64) bool {
                return line == 2;
            }
        };

        fn notify(_: *anyopaque) void {}

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const call = try appCall(&storage, &tmp, "closed-claim", "bypass", safe_ask_tool, &buffer);
            const now = (try waitUntil(&storage, call.action_id)).? - 1;
            storage.instance[0..4].* = .{ 0, 0, 0, 7 };
            const open: app_call_domain.OpenLine = .{ .context = &storage, .contains = OnlyLineTwo.contains };
            const closed: app_call_domain.Claimant = .{ .instance = hostId(7), .line = 1 };
            const next: app_call_domain.Claimant = .{ .instance = hostId(7), .line = 2 };
            const handles = [_][32]u8{ closed.handle(1), closed.handle(2), next.handle(1) };
            _ = (try storage.claimAppCall(call.root, &.{servedSafeAsk()}, &handles[0], now, .{})).claimed;
            try std.testing.expect(try storage.cutOffAppCall(open));
            var wake = try @import("../../DispatchWake.zig").init();
            defer wake.deinit();
            var unit: Unit = .{ .lane = &storage.lanes()[0] };
            unit.attach(wake.sender());
            defer {
                unit.stop();
                unit.detach();
            }
            var request: Request = .{ .store = &storage, .fixture = true, .memory = .init(std.testing.allocator), .wake = .{ .context = &wake, .notify = notify } };
            defer request.deinit();
            for (handles[1..], [_]?u64{ null, call.action_id }) |*handle, expected| {
                try request.submit(.{ .claim = .{ .input = .{ .lane = call.root, .served = &.{servedSafeAsk()}, .handle = handle, .clock = .{ .at = now }, .open = open }, .faults = .{} } });
                const claimed = while (true) {
                    while (request.state() == .waiting) if (unit.receive(false)) unit.settleForTesting();
                    const result = try request.collect();
                    if (result != .redirected) break result.app_claim;
                };
                try std.testing.expectEqual(expected, if (claimed == .claimed) claimed.claimed.binding.action_id else null);
                if (expected == null) try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, offered_again_text, .{call.action_id}));
            }
        }
    }.run);
}

test "Action diagnostics keep each interrupted offer after the App succeeds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const declaration = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"},\"replay\":\"safe\",\"restart_limit\":2}]";
            const served = app_tools.Served.of(&.{ .name = "ask", .owner = .app, .description = "Ask.", .input_schema = "{\"type\":\"object\"}", .app = .{ .replay = .safe, .restart_limit = 2 } });
            const call = try appCall(&storage, &tmp, "offers", "bypass", declaration, &buffer);
            const now = (try waitUntil(&storage, call.action_id)).? - 1;
            for (1..4) |n| {
                storage.instance[0..4].* = .{ 0, 0, 0, @intCast(n) };
                if (n > 1) try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
                const handle = (app_call_domain.Claimant{ .instance = hostId(@intCast(n)), .line = 1 }).handle(1);
                const claimed = (try storage.claimAppCall(call.root, &.{served}, &handle, now, .{})).claimed;
                if (n == 3) _ = try storage.settleActionAttemptResult(claimed.binding, .succeeded, .{ .value = .{ .text = "answered" }, .claimant = &handle }, .{});
            }
            const api = @import("../../diagnostic_read.zig");
            var request: api.Request = .{};
            try request.session.set(call.root);
            var page: api.Page = undefined;
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(2, page.count);
            for (page.rows[0..page.count], 1..) |row, n| {
                try std.testing.expectEqual(call.action_id, row.subject.action.id);
                try std.testing.expectEqual(n, row.subject.action.occurrence);
                try std.testing.expectEqual(.attempted, row.subject.action.edge);
                try std.testing.expect(row.evidence.?.primary.cause == .interrupted);
            }
        }
    }.run);
}

test "Action diagnostics fall back to acceptance position when the restart count exceeds the frozen limit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const call = try appCall(&storage, &tmp, "legacy", "bypass", safe_ask_tool, &buffer);
            try store_testing.exec(&storage, "UPDATE action_operation SET app_restarts_left=2 WHERE action_id=?1", .{call.action_id});
            try std.testing.expect(try unit_calls.expireAppCall(&storage, (try waitUntil(&storage, call.action_id)).?, .{}));
            const position = try store_testing.queryU64(&storage, "SELECT acceptance_position FROM action_operation WHERE action_id=?1", .{call.action_id});
            const api = @import("../../diagnostic_read.zig");
            var request: api.Request = .{};
            try request.session.set(call.root);
            var page: api.Page = undefined;
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(1, page.count);
            try std.testing.expectEqual(.legacy_terminal, page.rows[0].subject.action.edge);
            try std.testing.expectEqual(position, page.rows[0].subject.action.occurrence);
        }
    }.run);
}

test "Current and Full report unresolved app calls by their frozen offer through approval and bypass" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const call = try appCall(&storage, &tmp, "report-ask", "ask", two_app_tools, &buffer);
            try expectCall(&storage, &tmp, call, "pending", false);
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = call.action_id, .decision = .allow_once };
            try allow.key.set("report-allow");
            try allow.session.set(call.root);
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            try expectCall(&storage, &tmp, call, "allow_once", false);

            const bypass = try appCall(&storage, &tmp, "report-bypass", "bypass", two_app_tools, &buffer);
            var clear: wire_request.ConfigureCommand = .{};
            try clear.key.set("report-clear");
            try clear.session.set(bypass.root);
            declareAppTools(&clear.configuration, "[]");
            try std.testing.expect((try storage.configure(&clear, .{})) == .accepted);
            try expectCall(&storage, &tmp, bypass, "bypass", false);
            var promote: command_input.ActionBackgroundCommand = .{ .action_id = bypass.action_id };
            try promote.key.set("report-background");
            try promote.session.set(bypass.root);
            try std.testing.expect(storage.backgroundAction(.{ .command = &promote }, .{}) == .accepted);
            try expectCall(&storage, &tmp, bypass, "bypass", true);

            try store_testing.handDelete(&storage, "UPDATE model_output_item SET name_content_id=call_id_content_id WHERE operation_id=?1 AND call_ordinal=0", .{bypass.operation.operation_id});
            for ([_]protocol.ReportProfile{ .current, .full }) |profile| {
                try std.testing.expectError(error.SessionDamaged, shared_fixtures.testingSessionReportWithProfile(&storage, &tmp, bypass.root, 1024 * 1024, profile));
                try std.testing.expect(!storage.isFenced());
            }
        }

        fn expectCall(storage: *Store, tmp: *std.testing.TmpDir, call: AppCall, authorization: []const u8, background: bool) !void {
            for ([_]protocol.ReportProfile{ .current, .full }) |profile| {
                const bytes = try shared_fixtures.testingSessionReportWithProfile(storage, tmp, call.root, 1024 * 1024, profile);
                defer std.testing.allocator.free(bytes);
                const report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                defer report.deinit();
                const unresolved = report.value.object.get("actions").?.object.get("unresolved").?.array.items;
                try std.testing.expectEqual(1, unresolved.len);
                const action = unresolved[0].object;
                try std.testing.expectEqual(call.action_id, try std.fmt.parseInt(u64, action.get("action").?.string, 10));
                try std.testing.expectEqualStrings("ask", action.get("tool").?.string);
                try std.testing.expectEqualStrings(authorization, action.get("authorization").?.string);
                try std.testing.expect(!action.contains("server"));
                const running = report.value.object.get("background_actions").?.array.items;
                try std.testing.expectEqual(@intFromBool(background), running.len);
                if (background) {
                    try std.testing.expectEqualStrings("ask", running[0].object.get("tool").?.string);
                    try std.testing.expect(!running[0].object.contains("server"));
                }
            }
        }
    }.run);
}

test "SH-196 an app call reads in its Session's activity with its tool's name as its line" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            const call = try appCall(&storage, &tmp, "sh196", "bypass", two_app_tools, &buffer);
            var request: protocol.ActivityPage = .{};
            try request.session.set(call.root);
            const page = try store_core.activityPageForTesting(&storage, request);
            var calls: usize = 0;
            for (page.items[0..page.count]) |item| if (item.value == .call) {
                try std.testing.expectEqualStrings("ask", item.value.call.description.?.slice());
                calls += 1;
            };
            try std.testing.expectEqual(@as(usize, 1), calls);
        }
    }.run);
}

test "SH-197 after a real Store reopen clears every claim, recovery still offers a held safe call again and ends a held unsafe one" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            var safe_buffer: [128]u8 = undefined;
            var unsafe_buffer: [128]u8 = undefined;
            const safe = try appCall(&storage, &tmp, "sh197-safe", "bypass", safe_ask_tool, &safe_buffer);
            const unsafe = try appCall(&storage, &tmp, "sh197-unsafe", "bypass", two_app_tools, &unsafe_buffer);
            const now = (try waitUntil(&storage, safe.action_id)).? - 1;
            storage.instance[0..4].* = .{ 0, 0, 0, 7 };
            const claimant: app_call_domain.Claimant = .{ .instance = hostId(7), .line = 1 };
            _ = (try storage.claimAppCall(safe.root, &.{servedSafeAsk()}, &claimant.handle(1), now, .{})).claimed;
            _ = (try storage.claimAppCall(unsafe.root, &.{servedAsk()}, &claimant.handle(2), now, .{})).claimed;
            try storage.close();
            opened = false;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE sender_handle IS NOT NULL", .{}));
            try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
            try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
            try std.testing.expect(!try storage.recoverOneUncertainAction(.empty()));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, offered_again_text, .{safe.action_id}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='indeterminate'", .{unsafe.action_id}));
            const due = (try waitUntil(&storage, safe.action_id)).?;
            while (try unit_calls.expireAppCall(&storage, due, .{})) {}
            const api = @import("../../diagnostic_read.zig");
            var request: api.Request = .{};
            try request.session.set(safe.root);
            var page: api.Page = undefined;
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(2, page.count);
            for ([_]api.ActionEdge{ .attempted, .unattempted }, 0..) |edge, index| {
                const subject = page.rows[index].subject.action;
                try std.testing.expectEqual(safe.action_id, subject.id);
                try std.testing.expectEqual(1, subject.occurrence);
                const effect = page.rows[index].evidence.?.primary.effect;
                if (edge == .attempted) try std.testing.expectEqual(.possible, effect) else try std.testing.expectEqual(.excluded, effect);
                try std.testing.expectEqual(edge, subject.edge);
            }
        }
    }.run);
}

test "SH-198 an app call's line is its tool's name, and arguments that are not one JSON object are refused, not a failed settlement" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var buffer: [128]u8 = undefined;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("sh198-root", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            create.configuration.tools = .{};
            try create.configuration.permission_mode.value.set("bypass");
            declareAppTools(&create.configuration, two_app_tools);
            const reply = try storage.configure(&create, .{});
            try std.testing.expect(reply == .accepted);
            const root = copyRef(&buffer, reply.accepted.session.slice());
            const operation = try admitMessage(&storage, &tmp, "sh198-message", root);
            var calls = [_]TestingCall{
                .{ .item_id = "plain", .name = "ask", .encoded_call_id = "plain", .decoded_call_id = "plain", .encoded_arguments = "{\\\"q\\\":1}", .decoded_arguments = "{\"q\":1}" },
                .{ .item_id = "cut", .name = "ask", .encoded_call_id = "cut", .decoded_call_id = "cut", .encoded_arguments = "{\\\"q\\\":", .decoded_arguments = "{\"q\":" },
            };
            try settleCallsForTesting(&storage, &tmp, operation, "sh198-calls", &calls);
            const row = "SELECT count(*) FROM model_output_item WHERE operation_id=?1 AND call_ordinal=?2 AND call_label=?3 AND ";
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, row ++ "rejection_code IS NULL", .{ operation.operation_id, @as(u64, 0), "ask" }));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, row ++ "rejection_code='invalid_arguments'", .{ operation.operation_id, @as(u64, 1), "ask" }));
            var request: protocol.ActivityPage = .{};
            try request.session.set(root);
            _ = try store_core.activityPageForTesting(&storage, request);
        }
    }.run);
}

test "case distinct app and built in names survive an offer" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("case-root", "", try canonicalCwd(std.testing.io, &workspace), "model-a");
            create.configuration.tools = .{};
            try create.configuration.permission_mode.value.set("bypass");
            declareAppTools(&create.configuration, "[{\"name\":\"Bash\",\"description\":\"Test.\",\"input_schema\":{\"type\":\"object\"}}]");
            const reply = try storage.configure(&create, .{});
            try std.testing.expect(reply == .accepted);
            const root = reply.accepted.session.slice();
            const first = try admitMessage(&storage, &tmp, "case-first", root);
            var offer: Offered = undefined;
            try offerOf(&storage, first, &offer);
            try std.testing.expectEqual(tool_record.Owner.app, offer.owner("Bash").?);
            try std.testing.expectEqual(tool_record.Owner.rui, offer.owner("bash").?);
            try std.testing.expect(offer.owner("BASH") == null);
            var calls = [_]TestingCall{.{ .item_id = "case-item", .name = "Bash", .encoded_call_id = "case-call", .decoded_call_id = "case-call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            try settleCallsForTesting(&storage, &tmp, first, "case-calls", &calls);
            const action_id = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{first.operation_id});
            const now = (try waitUntil(&storage, action_id)).? - 1;
            const claimant = (app_call_domain.Claimant{ .instance = hostId(1), .line = 1 }).handle(1);
            const wrong = app_tools.Served.of(&.{ .name = "bash", .owner = .app, .description = "Test.", .input_schema = "{\"type\":\"object\"}" });
            const right = app_tools.Served.of(&.{ .name = "Bash", .owner = .app, .description = "Test.", .input_schema = "{\"type\":\"object\"}" });
            try std.testing.expect((try storage.claimAppCall(root, &.{wrong}, &claimant, now, .{})) == .idle);
            const claimed = (try storage.claimAppCall(root, &.{right}, &claimant, now, .{})).claimed;
            try std.testing.expectEqualStrings("Bash", claimed.name.slice());
            _ = try storage.settleActionAttemptResult(claimed.binding, .succeeded, .{ .value = .{ .text = "done" }, .claimant = &claimant }, .{});
            try resolutionText(&storage, action_id, "done");
        }
    }.run);
}

test "model requests follow product defaults across Host restart within child and loaded limits while retries keep the old offer" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const records = comptime testingHostToolRecords(&.{
                .{ .name = "former_default", .owner = .mcp, .server = "old", .description = "Former default.", .input_schema = "{\"type\":\"object\"}" },
            });
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            const historical: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &historical });
            var opened = true;
            defer if (opened) storage.close() catch unreachable;

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const old_names: []const []const u8 = &.{ "bash", "find_tools", "former_default" };
            const former = try configureMembership(&storage, old_names, null);
            const old_set = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT tool_set_id FROM head_settings session WHERE session_ref=?1", .{former.slice()});
            const retry_names: []const []const u8 = &.{ "bash", "find_tools" };
            var retry_create = try completeConfiguration("defaults-retry", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            retry_create.configuration.tools = try .of(retry_names);
            const retry_root = (try storage.configure(&retry_create, .{})).accepted.session;
            const first = try admitMessage(&storage, &tmp, "defaults-first", retry_root.slice());
            try expectFrozenToolNames(&storage, first, retry_names);
            try storage.settleModelAttemptFailure(first, .{ .uncorrelated = "temporary" }, .{ .retryable = .{ .waits_ms = .{ 1, 1, 1 } } }, .{});

            var root_buffer: [128]u8 = undefined;
            const root = try createRoot(&storage, "defaults-root", null, &root_buffer);
            var child_buffer: [128]u8 = undefined;
            const child = (try configureChild(&storage, "defaults-child", root, null, &child_buffer)).accepted;
            var legacy_buffer: [128]u8 = undefined;
            const legacy = try createRoot(&storage, "defaults-legacy", null, &legacy_buffer);
            var create = try completeConfiguration("defaults-loaded", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            create.configuration.tools = .{};
            create.configuration.loaded_tools = try .of(&.{"find_tools"});
            const loaded = (try storage.configure(&create, .{})).accepted.session;
            try create.key.set("defaults-restricted");
            create.configuration.tools = try .of(&.{"bash"});
            create.configuration.loaded_tools = .{};
            const restricted = (try storage.configure(&create, .{})).accepted.session;

            for ([_][]const u8{ root, child, legacy, loaded.slice() }) |session| {
                try store_testing.exec(&storage, "UPDATE session_revision SET tool_set_id=?2 WHERE session_ref=?1", .{ session, old_set });
            }
            try store_testing.exec(&storage, "UPDATE tool_record SET owner='rui',server='' WHERE name='former_default'", .{});
            try store_testing.exec(&storage, "UPDATE session SET follow_defaults=NULL WHERE session_ref=?1", .{legacy});
            try store_testing.exec(&storage, "UPDATE session SET follow_defaults=1 WHERE session_ref=?1", .{retry_root.slice()});
            try store_testing.exec(&storage, "UPDATE session_state SET offer_key=NULL", .{});
            try storage.close();
            opened = false;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;

            try store_testing.exec(&storage, "UPDATE model_call SET retry_due_at_ms=1 WHERE operation_id=?1", .{first.operation_id});
            var retry = (try shared_fixtures.admitRetryForTesting(&storage)).?;
            const retried = try retry.permit.consume();
            try std.testing.expectEqual(first.operation_id, retried.operation_id);
            try expectFrozenToolNames(&storage, retried, retry_names);
            try settleItemsForTesting(&storage, &tmp, retried, &.{"{\"type\":\"message\",\"id\":\"m0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}"}, "answer");

            var fresh_buffer: [128]u8 = undefined;
            const fresh = try createRoot(&storage, "defaults-fresh", null, &fresh_buffer);
            var current: Offered = undefined;
            try offerOf(&storage, try admitMessage(&storage, &tmp, "defaults-new", fresh), &current);
            try std.testing.expect(current.owner("timer") == .rui);
            try std.testing.expect(current.owner("former_default") == null);
            var names: [tool_defs.built_in_tool_set.records.len][]const u8 = undefined;
            var count: usize = 0;
            for (current.names[0..current.count]) |*name| {
                if (name.eql("read_image") or name.eql("web_search")) continue;
                names[count] = name.slice();
                count += 1;
            }
            var inherited_buffer: [128]u8 = undefined;
            const inherited = (try configureChild(&storage, "defaults-inherited", root, null, &inherited_buffer)).accepted;
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "defaults-current-parent", inherited), names[0..count]);
            var blocked_buffer: [128]u8 = undefined;
            const blocked = try configureChild(&storage, "defaults-blocked", child, &.{"timer"}, &blocked_buffer);
            try std.testing.expectEqual(protocol.ConfigurationRejection.tools_not_in_parent, blocked.rejected);
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "defaults-resume", root), names[0..count]);
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "defaults-next", retry_root.slice()), names[0..count]);
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "defaults-bounded", child), &.{ "bash", "find_tools" });
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "defaults-subset", loaded.slice()), &.{"find_tools"});
            var load: wire_request.ConfigureCommand = .{};
            load.session = loaded;
            try load.key.set("defaults-load");
            load.configuration.loaded_tools = try .of(&.{ "find_tools", "timer" });
            try std.testing.expect(try storage.configure(&load, .{}) == .accepted);
            const bytes = try shared_fixtures.testingSessionReportWithProfile(&storage, &tmp, loaded.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(bytes);
            const report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer report.deinit();
            const settings = report.value.object.get("session").?.object;
            try expectReportedToolNames(settings.get("tools").?, names[0..count]);
            try expectReportedToolNames(settings.get("loaded_tools").?, &.{ "find_tools", "timer" });
            const full = report.value.object.get("full").?.object;
            try expectReportedToolNames(full.get("session_revisions").?.array.items[0].object.get("tools").?, old_names);
            try expectReportedToolNames(full.get("model_operations").?.array.items[0].object.get("offered_tools").?, &.{"find_tools"});
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "defaults-explicit", restricted.slice()), &.{"bash"});
            try expectFrozenToolNames(&storage, try admitMessage(&storage, &tmp, "defaults-unknown", legacy), &.{ "bash", "find_tools" });
        }
    }.run);
}

test "admission holds the next app wait until a valid claim and never rewinds on safe reoffer" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var clock = std.testing.io.vtable.*;
            clock.now = appTime(10_000);
            try store_testing.testingStore(case, &storage, &tmp, .{ .userdata = std.testing.io.userdata, .vtable = &clock });
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("pair-root", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            create.configuration.tools = .{};
            try create.configuration.permission_mode.value.set("ask");
            declareAppTools(&create.configuration, safe_ask_tool);
            const root = (try storage.configure(&create, .{})).accepted.session;
            const operation = try admitMessage(&storage, &tmp, "pair-message", root.slice());
            try settleCallsForTesting(&storage, &tmp, operation, "pair-calls", &.{
                .{ .item_id = "first", .name = "ask", .encoded_call_id = "first", .decoded_call_id = "first", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                .{ .item_id = "second", .name = "ask", .encoded_call_id = "second", .decoded_call_id = "second", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            });
            const first = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation", .{});
            const second = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation", .{});
            var allow: protocol.PermissionDecisionCommand = .{ .session = root, .action_id = first, .decision = .allow_once };
            try allow.key.set("allow-first");
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            var clear: wire_request.ConfigureCommand = .{ .session = root };
            try clear.key.set("clear-app-tools");
            declareAppTools(&clear.configuration, "[]");
            try std.testing.expect(try storage.configure(&clear, .{}) == .busy);
            var later = allow;
            later.action_id = second;
            try later.key.set("too-early");
            const early = storage.decidePermission(&later, .{});
            try std.testing.expect(early == .rejected and early.rejected.code == .action_not_pending);
            try std.testing.expectEqual(null, try waitUntil(&storage, second));
            const claimant = storage.appClaimant(1);
            const served = [_]app_tools.Served{servedSafeAsk()};
            const closed: app_call_domain.OpenLine = .{ .context = &storage, .contains = noAppLines };
            try std.testing.expectEqual(first, (try storage.claimAppCall(root.slice(), &served, &claimant.handle(1), 10_000, .{})).claimed.binding.action_id);
            try std.testing.expectEqual(second, (try store_core.activityPageForTesting(&storage, .{ .session = root })).work.work.first_action.?);
            try std.testing.expect(try storage.cutOffAppCall(closed));
            try std.testing.expect(storage.decidePermission(&allow, .{}).accepted.replayed);
            clock.now = appTime(40_000);
            try later.key.set("allow-next");
            try std.testing.expect(storage.decidePermission(&later, .{}) == .accepted);
            try std.testing.expectEqual(40_000 + tool_record.default_app_wait_ms, (try waitUntil(&storage, second)).?);
            try std.testing.expectEqual(first, (try storage.claimAppCall(root.slice(), &served, &claimant.handle(2), 40_000, .{})).claimed.binding.action_id);
            try std.testing.expectEqual(second, (try storage.claimAppCall(root.slice(), &served, &claimant.handle(3), 40_000, .{})).claimed.binding.action_id);
            const applied = try storage.configure(&clear, .{});
            try std.testing.expect(applied == .accepted and !applied.accepted.replayed);
        }
    }.run);
}

const migrated_apps = "UPDATE session SET app_lane=session_ref WHERE session_ref='brhkcj';" ++
    "UPDATE tool_record SET owner='app',replay='safe',restart_limit=1,wait_ms=60000,description_content_id=1,input_schema_content_id=1 WHERE tool_record_id=1;" ++
    "UPDATE action_operation SET authorized=1,decided_at=1793781720,app_wait_ms=60000,app_restarts_left=1,app_wait_until=CASE WHEN action_id=1 THEN 70000 ELSE 30000 END";

test "a migrated app wait starts on the first eligible claim of its predecessor" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var clock = std.testing.io.vtable.*;
            clock.now = appTime(40_000);
            const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &clock };
            const history = @import("../old_store.zig");
            try history.openAt(case, &storage, &tmp, io, &.{ .format = 200, .sql = history.FormatSql.neutral(migrated_apps) });
            try storage.close();
            try history.reopen(case, &storage, &tmp, io);
            defer storage.close() catch unreachable;
            try std.testing.expectEqual(70_000, (try waitUntil(&storage, 1)).?);
            try std.testing.expectEqual(null, try waitUntil(&storage, 2));
            try std.testing.expect(!try unit_calls.expireAppCall(&storage, 40_000, .{}));
            const claimant = storage.appClaimant(1);
            const served = [_]app_tools.Served{app_tools.Served.of(&.{ .name = "bash", .owner = .app, .description = "", .input_schema = "", .app = .{ .replay = .safe, .restart_limit = 1, .wait_ms = 60_000 } })};
            const before = storage.appCallWaits();
            const generation = storage.commitGeneration();
            try std.testing.expectEqual(1, (try storage.claimAppCall("brhkcj", &served, &claimant.handle(1), 40_000, .{})).claimed.binding.action_id);
            try std.testing.expectEqual(before + 1, storage.appCallWaits());
            try std.testing.expectEqual(generation + 1, storage.commitGeneration());
            try std.testing.expectEqual(@as(?u64, 100_000), try waitUntil(&storage, 2));
            try std.testing.expectEqual(2, (try storage.claimAppCall("brhkcj", &served, &claimant.handle(2), 99_999, .{})).claimed.binding.action_id);
        }
    }.run);
}

test "a migrated app wait preserves eligible, claimed and safely reoffered deadlines" {
    const history = @import("../old_store.zig");
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            inline for (.{
                "UPDATE session_revision SET permission_mode=1 WHERE session_ref='brhkcj'",
                "UPDATE action_operation SET attempt_ordinal=1,attempt_at=1793781721,attempt_timeout_ms=60000 WHERE action_id=2",
                "UPDATE action_operation SET app_restarts_left=0 WHERE action_id=2",
                "UPDATE action_operation SET app_restarts_left=0 WHERE action_id=1",
            }) |state| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try history.openAt(case, &storage, &tmp, std.testing.io, &.{ .format = 200, .sql = history.FormatSql.neutral(migrated_apps ++ ";" ++ state) });
                defer storage.close() catch unreachable;
                try std.testing.expectEqual(70_000, (try waitUntil(&storage, 1)).?);
                try std.testing.expectEqual(30_000, (try waitUntil(&storage, 2)).?);
            }
        }
    }.run);
}

test "a migrated safe app reoffer needs no second admission but still respects Stop and expiry" {
    const history = @import("../old_store.zig");
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            inline for ([_]enum { fresh, stopped, expired, reoffered }{ .fresh, .stopped, .expired, .reoffered }) |state| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                var clock = std.testing.io.vtable.*;
                const now = if (state == .expired) 30_000 else 29_999;
                clock.now = appTime(now);
                const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &clock };
                const prior_claim = if (state == .fresh) "" else "UPDATE action_operation SET app_restarts_left=0 WHERE action_id=2";
                try history.openAt(case, &storage, &tmp, io, &.{ .format = 200, .sql = history.FormatSql.neutral(migrated_apps ++
                    ";UPDATE tool_record SET name='propose',owner='app',replay='safe',restart_limit=1,wait_ms=60000 WHERE tool_record_id=2;" ++
                    "UPDATE model_call SET tool_set_id=4 WHERE operation_id=2;" ++
                    "UPDATE model_output_item SET name_content_id=6 WHERE operation_id=2 AND call_ordinal=1;" ++ prior_claim) });
                defer storage.close() catch unreachable;
                try std.testing.expectEqual(@as(?u64, if (state == .fresh) null else 30_000), try waitUntil(&storage, 2));
                if (state == .stopped) {
                    var stop = try shared_fixtures.completeSessionStop("stop-reoffer", "brhkcj");
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                }
                const served = app_tools.Served.of(&.{ .name = "propose", .owner = .app, .description = "", .input_schema = "", .app = .{ .replay = .safe, .restart_limit = 1, .wait_ms = 60_000 } });
                const claim = try storage.claimAppCall("brhkcj", &.{served}, &storage.appClaimant(2).handle(1), now, .{});
                if (state == .reoffered) {
                    try std.testing.expect(claim == .claimed);
                    try std.testing.expectEqual(2, claim.claimed.binding.action_id);
                    try std.testing.expectEqual(30_000, (try waitUntil(&storage, 2)).?);
                    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, offered_again_text, .{1}));
                } else try std.testing.expect(claim == .idle);
            }
        }
    }.run);
}

test "a migrated app wait behind an automatic Action starts on handoff, retirement or pre-launch failure" {
    const history = @import("../old_store.zig");
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            inline for ([_]enum { retire, handoff, failed, recovery }{ .retire, .handoff, .failed, .recovery }) |outcome| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                var clock = std.testing.io.vtable.*;
                clock.now = appTime(40_000);
                const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &clock };
                const first = if (outcome == .retire)
                    "UPDATE tool_record SET name='input' WHERE tool_record_id=1;UPDATE model_output_item SET name_content_id=2 WHERE operation_id=2 AND call_ordinal=0"
                else
                    "UPDATE action_operation SET attempt_ordinal=1,attempt_at=1793781721,attempt_timeout_ms=1000 WHERE action_id=1";
                try history.openAt(case, &storage, &tmp, io, &.{ .format = 200, .sql = history.FormatSql.neutral(
                    "UPDATE session SET app_lane=session_ref WHERE session_ref='brhkcj';" ++
                        "UPDATE tool_record SET name='propose',owner='app',replay='unsafe',wait_ms=60000 WHERE tool_record_id=2;" ++
                        "UPDATE model_call SET tool_set_id=4 WHERE operation_id=2;" ++
                        "UPDATE model_output_item SET name_content_id=6 WHERE operation_id=2 AND call_ordinal=1;" ++
                        "UPDATE action_operation SET approval_position=NULL WHERE action_id=1;" ++
                        "UPDATE action_operation SET authorized=1,decided_at=1793781720,app_wait_ms=60000,app_wait_until=30000 WHERE action_id=2;" ++ first,
                ) });
                defer storage.close() catch unreachable;
                try std.testing.expectEqual(null, try waitUntil(&storage, 2));
                const binding: @import("../../attempt.zig").ActionAttemptBinding = .{ .session = "brhkcj".*, .action_id = 1, .parent_operation_id = 2, .turn_id = 2 };
                if (outcome == .handoff or outcome == .failed) try store_testing.exec(&storage, "UPDATE action_operation SET sender_handle='00112233445566778899aabbccddeeff' WHERE action_id=1", .{});
                switch (outcome) {
                    .recovery => try std.testing.expect(try storage.recoverOneUncertainAction(.empty())),
                    .retire => try @import("../opening.zig").retireUnavailable(&storage),
                    .handoff => {
                        const before = storage.appCallWaits();
                        try std.testing.expectError(error.InjectedCommitFailure, storage.acknowledgeAction(binding, .{ .before_commit = true }));
                        try std.testing.expectEqual(null, try waitUntil(&storage, 2));
                        try std.testing.expectEqual(before, storage.appCallWaits());
                        try storage.acknowledgeAction(binding, .{});
                    },
                    .failed => _ = try storage.settleActionAttempt(binding, .spawn_failed, "failed to launch", .{}),
                }
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=1 AND (resolved_at IS NOT NULL OR handed_off=1)", .{}));
                try std.testing.expectEqual(@as(?u64, 100_000), try waitUntil(&storage, 2));
            }
        }
    }.run);
}

test "bypass app waits all start together and 32 independent claims neither restart the timer nor add commits" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var clock = std.testing.io.vtable.*;
            clock.now = appTime(10_000);
            try store_testing.testingStore(case, &storage, &tmp, .{ .userdata = std.testing.io.userdata, .vtable = &clock });
            defer storage.close() catch unreachable;
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("app-bypass", "", try canonicalCwd(std.testing.io, &workspace), "model-a");
            create.configuration.tools = .{};
            try create.configuration.permission_mode.value.set("bypass");
            declareAppTools(&create.configuration, safe_ask_tool);
            const root = (try storage.configure(&create, .{})).accepted.session;
            const operation = try admitMessage(&storage, &tmp, "batch-message", root.slice());
            var calls: [32]TestingCall = undefined;
            var ids: [calls.len][8]u8 = undefined;
            for (&calls, &ids, 0..) |*call, *buffer, i| {
                const id = try std.fmt.bufPrint(buffer, "app-{d}", .{i});
                call.* = .{ .item_id = id, .name = "ask", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "{}", .decoded_arguments = "{}" };
            }
            try settleCallsForTesting(&storage, &tmp, operation, "batch-calls", &calls);
            const claimant = storage.appClaimant(1);
            const served = [_]app_tools.Served{servedSafeAsk()};
            const generation = storage.commitGeneration();
            const wakes = storage.appCallWaits();
            clock.now = appTime(40_000);
            for (1..calls.len + 1) |i| {
                const rounds = storage.testing_content_work.rounds;
                const result = try storage.claimAppCall(root.slice(), &served, &claimant.handle(i), 40_000, .{});
                try std.testing.expect(storage.testing_content_work.rounds - rounds <= shared_fixtures.round_budgets.get(.claimAppCall));
                try std.testing.expectEqual(10_000 + tool_record.default_app_wait_ms, (try waitUntil(&storage, result.claimed.binding.action_id)).?);
            }
            try std.testing.expectEqual(generation + calls.len, storage.commitGeneration());
            try std.testing.expectEqual(wakes, storage.appCallWaits());
        }
    }.run);
}
