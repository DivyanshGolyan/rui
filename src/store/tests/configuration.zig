const opening = @import("../opening.zig");
const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const stderr = @import("../../stderr.zig");
const connection = @import("../../connection.zig");
const protocol = @import("../../protocol.zig");
const model_capability = @import("../../model_capability.zig");
const wire_request = @import("../../wire_request.zig");
const tool_defs = @import("../../tools.zig");
const tool_set_domain = @import("../domain/tool_set.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const configuration_domain = @import("../domain/configuration.zig");
const configuration_admission = @import("../../configuration_admission.zig");
const content_domain = @import("../domain/content.zig");
const store_testing = @import("../testing.zig");
const ConfigurationContentAction = configuration_domain.ConfigurationContentAction;
const ConfigurationUpdatePlan = configuration_domain.ConfigurationUpdatePlan;
const ContentReader = content_domain.ContentReader;
const CurrentConfiguration = configuration_domain.CurrentConfiguration;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const configureTestSession = store_testing.configureTestSession;
const expectToolSetNames = shared_fixtures.expectToolSetNames;
const testingBytesContent = shared_fixtures.testingBytesContent;
const testingContent = shared_fixtures.testingContent;
const testingHostToolRecords = shared_fixtures.testingHostToolRecords;
const testingSessionReport = shared_fixtures.testingSessionReport;

test "a negative content id in saved settings reads as damage" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            inline for (.{
                "UPDATE session_revision SET instructions_content_id=-1 WHERE session_ref=?1",
                "UPDATE session_revision SET output_schema_content_id=-1 WHERE session_ref=?1",
                "UPDATE session_revision SET compaction_instructions_content_id=-1 WHERE session_ref=?1",
                "UPDATE session_revision SET metadata_content_id=-1 WHERE session_ref=?1",
            }) |damage| {
                errdefer std.debug.print("damage: {s}\n", .{damage});
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSession(&storage, "damaged");
                try store_testing.handDelete(&storage, damage, .{session.slice()});
                try std.testing.expectError(error.CorruptStore, store_core.readSessionForTesting(&storage, session.slice()));
            }
        }
    }.run);
}

test "Store admits a wire configuration with schema and app tools between other content ranges" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, io);
            defer storage.close() catch unreachable;
            var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = root[0..try tmp.dir.realPath(io, &root)];
            const body = "{\"version\":\"" ++ protocol.wire_version ++ "\",\"kind\":\"configure\",\"store\":\"s\",\"key\":\"ranges\",\"session\":\"\",\"configuration\":{\"model\":\"model-a\",\"instructions\":\"first\",\"outputSchema\":{},\"appTools\":[{\"name\":\"lookup\",\"description\":\"Find.\",\"input_schema\":{\"type\":\"object\"}}],\"compactionInstructions\":\"last\"}}";
            var retained: ?@import("../../named_scratch.zig").Owner = null;
            var ingress: wire_request.Ingress = undefined;
            ingress.init(std.testing.allocator, .{ .io = io, .content_length = body.len, .scratch_path = path, .request_number = 1, .retained_scratch = &retained, .expected_kind = .configure });
            defer ingress.deinit();
            try ingress.feed(body);
            const request = try ingress.finish();
            defer request.removeTemporaryContent(io) catch unreachable;
            const command = &request.configure;
            const defaults = try completeConfiguration("ranges", "", path, "model-a");
            command.configuration.workspace = defaults.configuration.workspace;
            command.configuration.provider = defaults.configuration.provider;
            const result = try storage.configure(command, .{});
            try std.testing.expect(result == .accepted);
            const saved = (try store_core.readSessionForTesting(&storage, result.accepted.session.slice())).?;
            try std.testing.expect(saved.instructions_id.? != saved.output_schema_id.?);
        }
    }.run);
}

test "failed declaration reads leave the command key reusable and malformed declarations replay" {
    try store_testing.forEachEngine(struct {
        fn failRead(_: ?*anyopaque, _: std.Io.File, _: []const []u8, _: u64) std.Io.File.ReadPositionalError!usize {
            return error.InputOutput;
        }

        fn run(case: *store_testing.Case) !void {
            const io = std.testing.io;
            var vtable = io.vtable.*;
            vtable.fileReadPositional = failRead;
            inline for (.{
                .{ "metadata", "{\"k\":\"v\"}", "{\"k\":1}", .invalid_metadata },
                .{ "app_tools", "[{\"name\":\"lookup\",\"description\":\"Find.\",\"input_schema\":{\"type\":\"object\"}}]", "[{}]", .invalid_app_tools },
            }) |example| {
                const name, const valid, const invalid, const refusal = example;
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var root: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = root[0..try tmp.dir.realPath(io, &root)];
                var command = try completeConfiguration("retry", "", workspace, "model-a");
                const field = &@field(command.configuration, name);
                field.* = try testingBytesContent(&tmp, "declaration", valid);
                defer command.removeTemporaryContent(io) catch unreachable;
                const file = field.file.?;
                for ([_]enum { read_error, short_read }{ .read_error, .short_read }) |fault| {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, io);
                    defer storage.close() catch unreachable;
                    switch (fault) {
                        .read_error => storage.io.vtable = &vtable,
                        .short_read => try file.setLength(io, valid.len - 1),
                    }
                    try std.testing.expect(try storage.configure(&command, .{}) == .infrastructure_failure);
                }
                try file.writePositionalAll(io, valid, 0);
                var recovered: Store = undefined;
                try store_testing.testingStore(case, &recovered, &tmp, io);
                defer recovered.close() catch unreachable;
                try std.testing.expect(!try recovered.commandExists(command.key.slice()));
                try std.testing.expectEqual(0, try store_testing.queryU64(&recovered, "SELECT count(*) FROM session_revision", .{}));
                for ([_]bool{ false, true }) |replayed| {
                    const result = try recovered.configure(&command, .{});
                    try std.testing.expect(result == .accepted);
                    try std.testing.expectEqual(replayed, result.accepted.replayed);
                }

                var malformed = try completeConfiguration("invalid", "", workspace, "model-a");
                @field(malformed.configuration, name) = try testingBytesContent(&tmp, "malformed", invalid);
                defer malformed.removeTemporaryContent(io) catch unreachable;
                for ([_]bool{ false, true }) |replayed| {
                    const result = try recovered.configure(&malformed, .{});
                    try std.testing.expect(result == .rejected);
                    try std.testing.expectEqual(refusal, result.rejected.code);
                    try std.testing.expectEqual(replayed, result.rejected.replayed);
                }
                try std.testing.expectEqual(1, try store_testing.queryU64(&recovered, "SELECT count(*) FROM session_revision", .{}));
            }
        }
    }.run);
}

test "a configure whose instructions and output schema are the same new bytes imports one row and verifies both files" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const rows = store_testing.content_beside_tools;

            const create_bytes = "{\"title\":\"same-create\"}";
            var create = try completeConfiguration("same-create", "", workspace, "model-a");
            create.configuration.instructions = try testingBytesContent(&tmp, "same-create-instructions", create_bytes);
            create.configuration.output_schema = try testingBytesContent(&tmp, "same-create-schema", create_bytes);
            defer create.removeTemporaryContent(std.testing.io) catch unreachable;
            const before_create = try store_testing.queryU64(&storage, rows, .{});
            const created = try storage.configure(&create, .{});
            try std.testing.expect(created == .accepted);
            try std.testing.expectEqual(before_create + 1, try store_testing.queryU64(&storage, rows, .{}));
            const session = created.accepted.session;
            const after_create = (try store_core.readSessionForTesting(&storage, session.slice())).?;
            try std.testing.expectEqual(after_create.instructions_id.?, after_create.output_schema_id.?);

            const update_bytes = "{\"title\":\"same-update\"}";
            var update = try completeConfiguration("same-update", session.slice(), workspace, "model-a");
            update.configuration.instructions = try testingBytesContent(&tmp, "same-update-instructions", update_bytes);
            update.configuration.output_schema = try testingBytesContent(&tmp, "same-update-schema", update_bytes);
            defer update.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try std.testing.expectEqual(before_create + 2, try store_testing.queryU64(&storage, rows, .{}));
            const after_update = (try store_core.readSessionForTesting(&storage, session.slice())).?;
            try std.testing.expectEqual(after_update.instructions_id.?, after_update.output_schema_id.?);
            try std.testing.expect(after_update.instructions_id.? != after_create.instructions_id.?);

            const claimed = "{\"title\":\"same-claim\"}";
            var forged = try completeConfiguration("same-forged", session.slice(), workspace, "model-a");
            forged.configuration.instructions = try testingBytesContent(&tmp, "same-forged-instructions", claimed);
            forged.configuration.output_schema = try testingBytesContent(&tmp, "same-forged-schema", "{\"title\":\"same-other\"}");
            forged.configuration.output_schema.digest = forged.configuration.instructions.digest;
            defer forged.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expect(try storage.configure(&forged, .{}) != .accepted);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key='same-forged'", .{}));
            try std.testing.expectEqual(before_create + 2, try store_testing.queryU64(&storage, rows, .{}));
        }
    }.run);
}

test "configuration pre-Workspace decisions allow model revisions" {
    const Case = struct {
        name: []const u8,
        has_current: bool,
        workspace_requested: bool,
        provider_requested: ?[]const u8,
        model_requested: ?[]const u8,
        expected: ?protocol.ConfigurationRejection,
    };
    const cases = [_]Case{
        .{
            .name = "new request uses Host provider",
            .has_current = false,
            .workspace_requested = true,
            .provider_requested = null,
            .model_requested = "model-a",
            .expected = null,
        },
        .{
            .name = "new complete request",
            .has_current = false,
            .workspace_requested = true,
            .provider_requested = "codex",
            .model_requested = "model-a",
            .expected = null,
        },
        .{
            .name = "different model is accepted",
            .has_current = true,
            .workspace_requested = true,
            .provider_requested = "codex",
            .model_requested = "model-b",
            .expected = null,
        },
        .{
            .name = "same binding is accepted",
            .has_current = true,
            .workspace_requested = false,
            .provider_requested = "codex",
            .model_requested = "model-a",
            .expected = null,
        },
        .{
            .name = "omitted binding is accepted",
            .has_current = true,
            .workspace_requested = false,
            .provider_requested = null,
            .model_requested = null,
            .expected = null,
        },
    };

    var existing: CurrentConfiguration = .{};
    existing.provider = connection.Name.parse("codex").?;
    try existing.model.set("model-a");
    existing.instructions_id = 11;
    existing.revision = 1;
    for (cases) |case| {
        var requested: wire_request.Configuration = .{};
        if (!case.has_current) {
            requested.tools = try .of(&.{"bash"});
            requested.permission_mode.state = .value;
            try requested.permission_mode.value.set("bypass");
            requested.reasoning_effort.state = .explicit_null;
            requested.compaction_trigger.state = .value;
            try requested.compaction_trigger.value.set("115200");
        }
        if (case.workspace_requested) {
            requested.workspace.state = .value;
            try requested.workspace.value.set("relative-or-different-workspace");
        }
        if (case.model_requested) |model| {
            requested.model.state = .value;
            try requested.model.value.set(model);
        }
        if (case.provider_requested) |provider| {
            requested.provider.state = .value;
            try requested.provider.value.set(provider);
        }
        const current: ?*const CurrentConfiguration = if (case.has_current) &existing else null;
        std.testing.expectEqual(
            case.expected,
            configuration_domain.configurationBeforeWorkspace(model_capability.default_facts, .@"openai-responses/2", current, &requested),
        ) catch |err| {
            std.debug.print("configuration pre-Workspace case failed: {s}\n", .{case.name});
            return err;
        };
    }
}

test "configure refuses a tool name the tool set lacks and a provider tool its provider does not run" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var routes = protocol.servedBuiltIns(.endpoint);
            try routes.put(.{ .name = connection.Name.parse("plain").?, .label = .{}, .route = .endpoint, .formats = .{ .fixed = .{ .codec = .@"anthropic-messages/1", .web_search = false } } });
            var storage: store_core.Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = routes });
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const Case = struct { provider: []const u8, names: []const []const u8, expected: ?protocol.ConfigurationRejection };
            for ([_]Case{
                .{ .provider = "codex", .names = &.{ "bash", "web_search" }, .expected = null },
                .{ .provider = "codex", .names = &.{"code_interpreter"}, .expected = .unknown_tool },
                .{ .provider = "plain", .names = &.{"web_search"}, .expected = .provider_tool_missing },
            }, 0..) |tool_case, index| {
                var key_buffer: [32]u8 = undefined;
                var create = try store_testing.completeConfiguration(try std.fmt.bufPrint(&key_buffer, "tools-refusal-{d}", .{index}), "", workspace, "model-a");
                try create.configuration.provider.value.set(tool_case.provider);
                create.configuration.tools = try .of(tool_case.names);
                const reply = try storage.configure(&create, .{});
                if (tool_case.expected) |code| {
                    try std.testing.expectEqual(code, reply.rejected.code);
                } else {
                    try std.testing.expect(reply == .accepted);
                }
            }
        }
    }.run);
}

test "Store configuration requires a model and, on a Host serving several, a provider" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);

            for (0..8) |mask| {
                var key_buffer: [32]u8 = undefined;
                var command = try completeConfiguration(
                    try std.fmt.bufPrint(&key_buffer, "presence-{d}", .{mask}),
                    "",
                    workspace,
                    "model-a",
                );
                if (mask & 1 == 0) command.configuration.workspace.state = .omitted;
                if (mask & 2 == 0) command.configuration.provider.state = .omitted;
                if (mask & 4 == 0) command.configuration.model.state = .omitted;
                const reply = try storage.configure(&command, .{});
                if (mask & 6 == 6) {
                    try std.testing.expect(reply == .accepted);
                } else {
                    const expected: u3 = @as(u3, if (mask & 4 == 0) 1 else 0) | @as(u3, if (mask & 2 == 0) 4 else 0);
                    try std.testing.expect(reply == .rejected);
                    try std.testing.expectEqual(protocol.ConfigurationRejection.missing_settings, reply.rejected.code);
                    try std.testing.expectEqual(expected, reply.rejected.missing.?.bits);
                    try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                    const replay = try storage.configure(&command, .{});
                    try std.testing.expect(replay == .rejected and replay.rejected.replayed);
                    try std.testing.expectEqual(protocol.ConfigurationRejection.missing_settings, replay.rejected.code);
                    try std.testing.expectEqual(expected, replay.rejected.missing.?.bits);
                }
            }

            var initial = try completeConfiguration("binding-initial", "", workspace, "model-a");
            const initial_reply = try storage.configure(&initial, .{});
            try std.testing.expect(initial_reply == .accepted);
            const session = initial_reply.accepted.session;
            const observation = try storage.inspectSessionForTesting(session.slice());
            try std.testing.expectEqualStrings("codex", observation.provider.?.slice());
            try std.testing.expectEqualStrings("model-a", observation.model.slice());

            var equal: wire_request.ConfigureCommand = .{};
            try equal.key.set("binding-equal");
            equal.session = session;
            equal.configuration.provider.state = .value;
            try equal.configuration.provider.value.set("codex");
            equal.configuration.model.state = .value;
            try equal.configuration.model.value.set("model-a");
            try std.testing.expect(try storage.configure(&equal, .{}) == .accepted);

            var different = equal;
            try different.key.set("binding-different");
            different.configuration.model.value.len = 0;
            try different.configuration.model.value.set("model-a ");
            const changed = try storage.configure(&different, .{});
            try std.testing.expect(changed == .accepted);
            try std.testing.expectEqual(@as(u64, 3), changed.accepted.revision);
            try std.testing.expectEqualStrings("model-a ", (try storage.inspectSessionForTesting(session.slice())).model.slice());
            var changes: protocol.ActivityPage = .{ .kinds = .initOne(.session_changed) };
            changes.session = session;
            const activity = try store_core.activityPageForTesting(&storage, changes);
            try std.testing.expectEqual(@as(usize, 1), activity.count);
            try std.testing.expectEqual(protocol.SessionField.model, activity.items[0].value.session_changed.field);
            try std.testing.expectEqual(changed.accepted.revision, activity.items[0].value.session_changed.revision);
        }
    }.run);
}

test "a Session checks retained and requested tools before recording the destination codec" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var routes = protocol.servedBuiltIns(.endpoint);
            try routes.put(.{ .name = connection.Name.parse("work").?, .label = .{}, .route = .key_file, .formats = .{ .fixed = .{ .codec = .@"openai-responses/3", .web_search = true } } });
            try routes.put(.{ .name = connection.Name.parse("plain").?, .label = .{}, .route = .endpoint, .formats = .{ .fixed = .{ .codec = .@"anthropic-messages/1", .web_search = false } } });
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = routes });
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var initial = try completeConfiguration("switch-initial", "", workspace, "model-a");
            initial.configuration.provider.state = .value;
            try initial.configuration.provider.value.set("chatgpt");
            const created = try storage.configure(&initial, .{});
            try std.testing.expect(created == .accepted);
            const session = created.accepted.session;
            const before = try storage.inspectSessionForTesting(session.slice());

            var plain: wire_request.ConfigureCommand = .{};
            try plain.key.set("switch-to-plain");
            try plain.session.set(session.slice());
            plain.configuration.provider.state = .value;
            try plain.configuration.provider.value.set("plain");
            const kept_tools = try storage.configure(&plain, .{});
            try std.testing.expect(kept_tools == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.provider_tool_missing, kept_tools.rejected.code);
            try std.testing.expectEqual(before.revision, (try storage.inspectSessionForTesting(session.slice())).revision);
            var named: wire_request.ConfigureCommand = .{};
            try named.key.set("switch-to-plain-named");
            try named.session.set(session.slice());
            named.configuration.provider.state = .value;
            try named.configuration.provider.value.set("plain");
            named.configuration.tools.state = .value;
            named.configuration.tools.count = 0;
            named.configuration.tools.names.len = 0;
            try named.configuration.tools.insert("web_search");
            const named_tools = try storage.configure(&named, .{});
            try std.testing.expect(named_tools == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.provider_tool_missing, named_tools.rejected.code);

            var move: wire_request.ConfigureCommand = .{};
            try move.key.set("switch-to-work");
            try move.session.set(session.slice());
            move.configuration.provider.state = .value;
            try move.configuration.provider.value.set("work");
            const moved = try storage.configure(&move, .{});
            try std.testing.expect(moved == .accepted);
            try std.testing.expectEqual(before.revision + 1, moved.accepted.revision);
            const after = try storage.inspectSessionForTesting(session.slice());
            try std.testing.expectEqualStrings("work", after.provider.?.slice());
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.session_changes ++ "SELECT count(*) FROM session_change WHERE field='provider' AND revision=?1", .{moved.accepted.revision}));

            var other: wire_request.ConfigureCommand = .{};
            try other.key.set("switch-to-codex");
            try other.session.set(session.slice());
            other.configuration.provider.state = .value;
            try other.configuration.provider.value.set("codex");
            const switched = try storage.configure(&other, .{});
            try std.testing.expectEqual(after.revision + 1, switched.accepted.revision);
            try std.testing.expectEqualStrings("codex", (try storage.inspectSessionForTesting(session.slice())).provider.?.slice());
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE revision=?1 AND codec='openai-responses/2'", .{switched.accepted.revision}));

            try named.key.set("switch-without-search");
            named.configuration.tools = try .of(&.{});
            const messages = try storage.configure(&named, .{});
            try std.testing.expectEqual(switched.accepted.revision + 1, messages.accepted.revision);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE revision=?1 AND codec='anthropic-messages/1'", .{messages.accepted.revision}));
        }
    }.run);
}

pub fn catalogPolicy(name: []const u8, provider: ?[]const u8) connection.Connection {
    return .{
        .name = connection.Name.parse(name).?,
        .label = name,
        .base_url = "https://gateway.example/v1",
        .credential = .none,
        .headers = &.{},
        .refusals = &.{},
        .formats = &.{.{ .family = .responses, .dialect = .@"openai-responses/3", .web_search = true }},
        .assign = &.{},
        .models = .{ .list = .catalog, .allow = null, .catalog_provider = provider },
    };
}

test "connection switch refreshes only default-derived compaction trigger" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const choices = [_]?[]const u8{ null, "244800", "12345", null };
            for (choices, 0..) |choice, index| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var routes = protocol.servedBuiltIns(.endpoint);
                const work = catalogPolicy("work", "Work.ai");
                try routes.put(.{ .name = work.name, .label = .{}, .route = .key_file, .formats = .{ .policy = &work } });
                var storage: Store = undefined;
                try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = routes });
                var opened = true;
                defer if (opened) storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                try storage.saveModelFacts(&.{
                    .{ .provider = "Work.ai", .id = "shared", .context_window = 1000000, .efforts = .initOne(.high) },
                    .{ .provider = "openai", .id = "shared", .context_window = 400000, .efforts = .initOne(.low) },
                    .{ .provider = "work.ai", .id = "shared", .context_window = 100, .efforts = .initOne(.high) },
                }, null, null);
                var initial = try completeConfiguration("default-initial", "", workspace, "shared");
                try initial.configuration.provider.value.set("chatgpt");
                if (choice) |value| {
                    try initial.configuration.compaction_trigger.value.set(value);
                } else initial.configuration.compaction_trigger.state = .omitted;
                const session = (try storage.configure(&initial, .{})).accepted.session;
                const before: ?u64 = if (index == 2) 12345 else 244800;
                try std.testing.expectEqual(before, (try storage.inspectSessionForTesting(session.slice())).compaction_trigger);
                if (index == 3) {
                    var equal: wire_request.ConfigureCommand = .{};
                    try equal.key.set("equal-edit");
                    try equal.session.set(session.slice());
                    equal.configuration.compaction_trigger.state = .value;
                    try equal.configuration.compaction_trigger.value.set("244800");
                    try std.testing.expect(try storage.configure(&equal, .{}) == .accepted);
                }
                opened = false;
                try storage.close();
                try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = routes });
                opened = true;
                var move: wire_request.ConfigureCommand = .{};
                try move.session.set(session.slice());
                move.configuration.provider.state = .value;
                try move.configuration.provider.value.set("work");
                try move.key.set("keep-unsupported-effort");
                try std.testing.expectEqual(protocol.ConfigurationRejection.unsupported_reasoning_effort, (try storage.configure(&move, .{})).rejected.code);
                try move.key.set("default-move");
                move.configuration.reasoning_effort.state = .value;
                try move.configuration.reasoning_effort.value.set("high");
                const moved = try storage.configure(&move, .{});
                try std.testing.expect(moved == .accepted);
                const expected: ?u64 = if (index == 0) 900000 else before;
                try std.testing.expectEqual(expected, (try storage.inspectSessionForTesting(session.slice())).compaction_trigger);
                const replay = try storage.configure(&move, .{});
                try std.testing.expect(replay == .accepted and replay.accepted.replayed);
                var reset: wire_request.ConfigureCommand = .{};
                try reset.key.set("default-reset");
                try reset.session.set(session.slice());
                reset.configuration.compaction_trigger.state = .explicit_null;
                try std.testing.expect(try storage.configure(&reset, .{}) == .accepted);
                try std.testing.expectEqual(@as(?u64, 900000), (try storage.inspectSessionForTesting(session.slice())).compaction_trigger);
                const original_move = move;
                try move.key.set("default-return");
                try move.configuration.provider.value.set("chatgpt");
                try move.configuration.reasoning_effort.value.set("low");
                try std.testing.expect(try storage.configure(&move, .{}) == .accepted);
                const returned = try storage.inspectSessionForTesting(session.slice());
                try std.testing.expectEqual(@as(?u64, 244800), returned.compaction_trigger);
                const later_replay = try storage.configure(&original_move, .{});
                try std.testing.expect(later_replay == .accepted and later_replay.accepted.replayed);
                try std.testing.expectEqual(moved.accepted.revision, later_replay.accepted.revision);
                const after_replay = try storage.inspectSessionForTesting(session.slice());
                try std.testing.expectEqual(returned.revision, after_replay.revision);
                try std.testing.expectEqualStrings("chatgpt", after_replay.provider.?.slice());
                try std.testing.expectEqual(returned.compaction_trigger, after_replay.compaction_trigger);
            }
        }
    }.run);
}

test "model-only changes select the configured codec and retain a default-derived compaction trigger" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var initial = try completeConfiguration("model-only-initial", "", workspace, "gpt-6.1-sol");
            try initial.configuration.provider.value.set("openai");
            initial.configuration.compaction_trigger.state = .omitted;
            const session = (try storage.configure(&initial, .{})).accepted.session;
            const before = (try storage.inspectSessionForTesting(session.slice())).compaction_trigger;
            var change: wire_request.ConfigureCommand = .{};
            try store_testing.exec(&storage, "UPDATE session_revision SET codec='openai-responses/1' WHERE session_ref=?1", .{session.slice()});
            try change.key.set("model-unchanged");
            try change.session.set(session.slice());
            change.configuration.model.state = .value;
            try change.configuration.model.value.set("gpt-6.1-sol");
            try std.testing.expect(try storage.configure(&change, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1 AND codec='openai-responses/1'", .{session.slice()}));
            try change.key.set("model-only-change");
            try change.configuration.model.value.set("gpt-6.2-astra");
            try std.testing.expect(try storage.configure(&change, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1 AND revision=3 AND codec='openai-responses/2'", .{session.slice()}));
            try std.testing.expectEqual(before, (try storage.inspectSessionForTesting(session.slice())).compaction_trigger);
            try std.testing.expectEqual(@as(?u64, 244800), before);
        }
    }.run);
}

test "format 104 compaction values remain unchanged until reset" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            @setEvalBranchQuota(100_000);
            const old_store = @import("../old_store.zig");
            const start: old_store.Start = .{ .format = 104, .sql = old_store.FormatSql.neutral(
                "UPDATE session SET model='claude-opus-5-5',reasoning_effort='low',compaction_trigger=244800 WHERE session_ref='d8mv7p';" ++
                    "UPDATE session_revision SET model='claude-opus-5-5',reasoning_effort='low',codec='openai-responses/2',compaction_trigger=244800 WHERE session_ref='d8mv7p';" ++
                    "UPDATE session SET model='claude-opus-5-5',reasoning_effort='low',compaction_trigger=12345 WHERE session_ref='brhkcj';" ++
                    "UPDATE session_revision SET model='claude-opus-5-5',reasoning_effort='low',codec='openai-responses/2',compaction_trigger=12345 WHERE session_ref='brhkcj'",
            ) };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try old_store.openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            const rows = [_]struct { session: []const u8, expected: u64, key: []const u8 }{
                .{ .session = "d8mv7p", .expected = 244800, .key = "legacy-equal" },
                .{ .session = "brhkcj", .expected = 12345, .key = "legacy-other" },
            };
            for (rows) |row| {
                var move: wire_request.ConfigureCommand = .{};
                try move.key.set(row.key);
                try move.session.set(row.session);
                move.configuration.provider.state = .value;
                try move.configuration.provider.value.set("openai");
                try std.testing.expect(try storage.configure(&move, .{}) == .accepted);
                try std.testing.expectEqual(@as(?u64, row.expected), (try storage.inspectSessionForTesting(row.session)).compaction_trigger);
            }
            try storage.saveModelFacts(&.{.{ .provider = "openai", .id = "claude-opus-5-5", .context_window = 1000000, .efforts = .initOne(.low) }}, null, null);
            var reset: wire_request.ConfigureCommand = .{};
            try reset.key.set("legacy-reset");
            try reset.session.set("d8mv7p");
            reset.configuration.compaction_trigger.state = .explicit_null;
            try std.testing.expect(try storage.configure(&reset, .{}) == .accepted);
            try std.testing.expectEqual(@as(?u64, 900000), (try storage.inspectSessionForTesting("d8mv7p")).compaction_trigger);
            var move_back: wire_request.ConfigureCommand = .{};
            try move_back.key.set("legacy-reset-move");
            try move_back.session.set("d8mv7p");
            move_back.configuration.provider.state = .value;
            try move_back.configuration.provider.value.set("codex");
            try std.testing.expect(try storage.configure(&move_back, .{}) == .accepted);
            try std.testing.expectEqual(@as(?u64, 244800), (try storage.inspectSessionForTesting("d8mv7p")).compaction_trigger);
        }
    }.run);
}

test "INS-20 a Session's switch of connection is an Activity row naming the connection it switched to, and no other change names one" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var routes = protocol.servedBuiltIns(.endpoint);
            try routes.put(.{ .name = connection.Name.parse("work").?, .label = .{}, .route = .key_file, .formats = .{ .fixed = .{ .codec = .@"openai-responses/3", .web_search = true } } });
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = routes });
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var initial = try completeConfiguration("names-initial", "", workspace, "model-a");
            initial.configuration.provider.state = .value;
            try initial.configuration.provider.value.set("chatgpt");
            const session = (try storage.configure(&initial, .{})).accepted.session;
            var move = try completeConfiguration("names-move", session.slice(), workspace, "model-a");
            move.configuration.provider.state = .value;
            try move.configuration.provider.value.set("work");
            move.configuration.label.state = .value;
            try move.configuration.label.value.set("renamed");
            const moved = try storage.configure(&move, .{});
            try std.testing.expect(moved == .accepted);
            var changes: protocol.ActivityPage = .{ .kinds = .initOne(.session_changed) };
            changes.session = session;
            const activity = try store_core.activityPageForTesting(&storage, changes);
            var named: usize = 0;
            for (activity.items[0..activity.count]) |item| {
                const row = item.value.session_changed;
                try std.testing.expectEqual(moved.accepted.revision, row.revision);
                try std.testing.expectEqual(row.field == .provider, row.provider != null);
                if (row.provider) |name| {
                    try std.testing.expectEqualStrings("work", name.slice());
                    named += 1;
                }
            }
            try std.testing.expectEqual(@as(usize, 2), activity.count);
            try std.testing.expectEqual(@as(usize, 1), named);
        }
    }.run);
}

test "Permission Mode persists across Host restart until a configure changes it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var storage_open = true;
            defer if (storage_open) storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "mode-persist", "bypass");
            try storage.close();
            storage_open = false;
            var reopened: Store = undefined;
            try store_testing.testingStore(case, &reopened, &tmp, std.testing.io);
            defer reopened.close() catch unreachable;
            try std.testing.expectEqualStrings("bypass", (try reopened.inspectSessionForTesting(session.slice())).permission_mode.slice());
            var change: wire_request.ConfigureCommand = .{};
            try change.key.set("mode-persist-change");
            try change.session.set(session.slice());
            change.configuration.permission_mode.state = .value;
            try change.configuration.permission_mode.value.set("ask");
            try std.testing.expect(try reopened.configure(&change, .{}) == .accepted);
            try std.testing.expectEqualStrings("ask", (try reopened.inspectSessionForTesting(session.slice())).permission_mode.slice());
        }
    }.run);
}

test "an unserved connection name rejects mixed configuration atomically and replays exact shape" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var initial = try completeConfiguration("atomic-initial", "", workspace, "model-a");
            const created_session_0_reply = try storage.configure(&initial, .{});
            try std.testing.expect(created_session_0_reply == .accepted);
            const created_session_0 = created_session_0_reply.accepted.session;

            var update: wire_request.ConfigureCommand = .{};
            try update.key.set("atomic-unsupported");
            try update.session.set(created_session_0.slice());
            update.configuration.provider.state = .value;
            try update.configuration.provider.value.set("anthropic");
            update.configuration.instructions = try testingBytesContent(&tmp, "atomic-instructions", "new instructions");
            update.configuration.output_schema = try testingBytesContent(&tmp, "atomic-schema", "{}");
            update.configuration.tools.state = .value;
            update.configuration.tools.count = 0;
            update.configuration.permission_mode.state = .value;
            try update.configuration.permission_mode.value.set("bypass");
            defer update.removeTemporaryContent(std.testing.io) catch unreachable;
            const content_count = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
            const revision_count = try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{});
            const rejected = try storage.configure(&update, .{});
            try std.testing.expect(rejected == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.connection_unserved, rejected.rejected.code);
            try std.testing.expectEqual(content_count, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
            try std.testing.expectEqual(revision_count, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision", .{}));
            const current = try storage.inspectSessionForTesting(created_session_0.slice());
            try std.testing.expectEqual(@as(u64, 1), current.revision);
            try expectToolSetNames(&storage, current.tool_set_id, &.{ "bash", "web_search" });
            try std.testing.expectEqualStrings("bypass", current.permission_mode.slice());
            const replay = try storage.configure(&update, .{});
            try std.testing.expect(replay == .rejected and replay.rejected.replayed);

            var omitted: wire_request.ConfigureCommand = .{};
            try omitted.key.set("provider-shape");
            try omitted.session.set(created_session_0.slice());
            omitted.configuration.tools.state = .value;
            omitted.configuration.tools.count = 0;
            try std.testing.expect(try storage.configure(&omitted, .{}) == .accepted);
            var explicit = omitted;
            explicit.configuration.provider.state = .value;
            try explicit.configuration.provider.value.set("codex");
            try std.testing.expect(try storage.configure(&explicit, .{}) == .conflict);
            try std.testing.expect((try storage.configure(&omitted, .{})).accepted.replayed);
        }
    }.run);
}

test "an omitted tool list offers skill with no skills, and an explicit list stays without it" {
    try store_testing.forEachEngine(struct {
        fn offersTool(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, name: []const u8) !bool {
            const bytes = try testingSessionReport(storage, tmp, session, 1024 * 1024);
            defer std.testing.allocator.free(bytes);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer parsed.deinit();
            for (parsed.value.object.get("session").?.object.get("tools").?.array.items) |tool| {
                if (std.mem.eql(u8, tool.string, name)) return true;
            }
            return false;
        }

        fn expectOfferedExactly(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, names: []const []const u8) !void {
            const bytes = try testingSessionReport(storage, tmp, session, 1024 * 1024);
            defer std.testing.allocator.free(bytes);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer parsed.deinit();
            const offered = parsed.value.object.get("session").?.object.get("tools").?.array.items;
            try std.testing.expectEqual(names.len, offered.len);
            for (names, offered) |name, tool| try std.testing.expectEqualStrings(name, tool.string);
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);

            var defaulted = try completeConfiguration("skill-default", "", workspace, "model-a");
            defaulted.configuration.tools.state = .omitted;
            const defaulted_reply = try storage.configure(&defaulted, .{});
            try std.testing.expect(defaulted_reply == .accepted);
            try std.testing.expect(try offersTool(&storage, &tmp, defaulted_reply.accepted.session.slice(), "skill"));

            var restricted = try completeConfiguration("skill-restricted", "", workspace, "model-a");
            restricted.configuration.tools = try .of(&.{"bash"});
            const restricted_reply = try storage.configure(&restricted, .{});
            try std.testing.expect(restricted_reply == .accepted);
            try expectOfferedExactly(&storage, &tmp, restricted_reply.accepted.session.slice(), &.{"bash"});
        }
    }.run);
}

test "creation accepts omitted Host settings and preserves its supplied Workspace without Bash" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var missing_model = try completeConfiguration("missing-model", "", workspace, "model-a");
            missing_model.configuration.model.state = .omitted;
            const missing_model_reply = try storage.configure(&missing_model, .{});
            try std.testing.expect(missing_model_reply == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.missing_settings, missing_model_reply.rejected.code);
            try std.testing.expectEqual(@as(u3, 0b001), missing_model_reply.rejected.missing.?.bits);
            inline for (.{ "reasoning_effort", "compaction_trigger", "tools", "permission_mode" }) |field| {
                var command = try completeConfiguration("missing-" ++ field, "", workspace, "model-a");
                @field(command.configuration, field).state = .omitted;
                const reply = try storage.configure(&command, .{});
                try std.testing.expect(reply == .accepted);
                const observed = try storage.inspectSessionForTesting(reply.accepted.session.slice());
                try std.testing.expectEqual(@as(?protocol.ReasoningEffort, .low), observed.reasoning_effort);
                try std.testing.expectEqualStrings("model-a", observed.model.slice());
            }
            var missing = try completeConfiguration("unused-missing", "", "/does-not-exist/rui-unused-workspace", "model-a");
            missing.configuration.tools = try .of(&.{});
            const refused = try storage.configure(&missing, .{});
            try std.testing.expect(refused == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.invalid_workspace, refused.rejected.code);
            var command = try completeConfiguration("unused-supplied", "", workspace, "model-a");
            command.configuration.tools = try .of(&.{});
            const reply = try storage.configure(&command, .{});
            try std.testing.expect(reply == .accepted);
            const observed = try storage.inspectSessionForTesting(reply.accepted.session.slice());
            try expectToolSetNames(&storage, observed.tool_set_id, &.{});
            try std.testing.expectEqualStrings("codex", observed.provider.?.slice());
            try std.testing.expectEqualStrings(workspace, observed.workspace.slice());
            var enable: wire_request.ConfigureCommand = .{};
            try enable.key.set("enable-bash");
            enable.session = reply.accepted.session;
            enable.configuration.tools = try .of(&.{"bash"});
            try std.testing.expect(try storage.configure(&enable, .{}) == .accepted);
            const enabled = try storage.inspectSessionForTesting(reply.accepted.session.slice());
            try std.testing.expectEqualStrings(workspace, enabled.workspace.slice());
            try expectToolSetNames(&storage, enabled.tool_set_id, &.{"bash"});
        }
    }.run);
}

test "ADM-33 root and child creation check tools against the chosen connection" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Host = enum { serves_codex, serves_nothing };
            const Binding = enum { codex, chatgpt, gateway, omitted };
            const Tools = enum { omitted, web_search, code_interpreter };
            for (std.enums.values(Host)) |host| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var routes: protocol.Served = .{};
                if (host == .serves_codex) try routes.put(protocol.servedEntry(.codex, .endpoint));
                var storage: Store = undefined;
                try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = routes });
                defer storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var parent_key_buffer: [48]u8 = undefined;
                const parent_key = try std.fmt.bufPrint(&parent_key_buffer, "adm33-{s}-parent", .{@tagName(host)});
                var parent = try completeConfiguration(parent_key, "", workspace, "model-a");
                parent.configuration.provider.state = .omitted;
                parent.configuration.tools.state = .value;
                parent.configuration.tools.count = 0;
                parent.configuration.tools.names.len = 0;
                for (tool_defs.built_in_tool_set.records) |record| try parent.configuration.tools.insert(record.name);
                const parent_reply = try storage.configure(&parent, .{});
                try std.testing.expect(parent_reply == .accepted);
                const parent_session = parent_reply.accepted.session;
                for (std.enums.values(Binding)) |binding| for ([_]bool{ false, true }) |inherited| for (std.enums.values(Tools)) |tools| {
                    if (inherited and binding != .omitted) continue;
                    var key_buffer: [96]u8 = undefined;
                    const key = try std.fmt.bufPrint(&key_buffer, "adm33-{s}-{s}-{s}-{s}", .{ @tagName(host), @tagName(binding), @tagName(tools), if (inherited) "child" else "standalone" });
                    var command: wire_request.ConfigureCommand = .{};
                    if (inherited) {
                        try command.key.set(key);
                        command.configuration.parent.state = .value;
                        try command.configuration.parent.value.set(parent_session.slice());
                        command.configuration.model.state = .value;
                        try command.configuration.model.value.set("model-a");
                    } else {
                        command = try completeConfiguration(key, "", workspace, "model-a");
                        switch (binding) {
                            .codex => try command.configuration.provider.value.set("codex"),
                            .chatgpt => try command.configuration.provider.value.set("chatgpt"),
                            .gateway => try command.configuration.provider.value.set("gateway"),
                            .omitted => command.configuration.provider.state = .omitted,
                        }
                    }
                    switch (tools) {
                        .omitted => command.configuration.tools.state = .omitted,
                        .web_search => command.configuration.tools = try .of(&.{"web_search"}),
                        .code_interpreter => command.configuration.tools = try .of(&.{"code_interpreter"}),
                    }
                    const unknown = binding == .gateway;
                    const expected: ?protocol.ConfigurationRejection = if (!inherited and unknown)
                        .connection_unserved
                    else if (tools == .code_interpreter)
                        .unknown_tool
                    else
                        null;
                    const before = try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{});
                    const reply = try storage.configure(&command, .{});
                    if (expected) |code| {
                        try std.testing.expect(reply == .rejected);
                        try std.testing.expectEqual(code, reply.rejected.code);
                        try std.testing.expectEqual(before, try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                    } else {
                        try std.testing.expect(reply == .accepted);
                        const observed = try storage.inspectSessionForTesting(reply.accepted.session.slice());
                        const bound = if (!inherited and binding == .chatgpt) "chatgpt" else "codex";
                        try std.testing.expectEqualStrings(bound, observed.provider.?.slice());
                        try std.testing.expectEqual(before + 1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                    }
                };
            }
        }
    }.run);
}

test "compactAt enforces only known context windows on create and update" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const window: u64 = @import("../../model_catalog.zig").find(model_capability.default_facts, "gpt-6.1-sol").?.context_window.?;
            var buffer: [20]u8 = undefined;
            var command = try completeConfiguration("too-large-create", "", workspace, "gpt-6.1-sol");
            try command.configuration.compaction_trigger.value.set(try std.fmt.bufPrint(&buffer, "{d}", .{window + 1}));
            var reply = try storage.configure(&command, .{});
            try std.testing.expect(reply == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.compact_at_too_large, reply.rejected.code);
            try std.testing.expect((try storage.configure(&command, .{})).rejected.replayed);
            try command.key.set("u64-too-large-create");
            try command.configuration.compaction_trigger.value.set("18446744073709551615");
            const huge = try storage.configure(&command, .{});
            try std.testing.expect(huge == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.compact_at_too_large, huge.rejected.code);
            try command.key.set("window-boundary");
            try command.configuration.compaction_trigger.value.set(try std.fmt.bufPrint(&buffer, "{d}", .{window}));
            reply = try storage.configure(&command, .{});
            try std.testing.expect(reply == .accepted);
            var patch: wire_request.ConfigureCommand = .{};
            try patch.key.set("too-large-update");
            patch.session = reply.accepted.session;
            patch.configuration.compaction_trigger.state = .value;
            try patch.configuration.compaction_trigger.value.set(try std.fmt.bufPrint(&buffer, "{d}", .{window + 1}));
            const refused = try storage.configure(&patch, .{});
            try std.testing.expect(refused == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.compact_at_too_large, refused.rejected.code);
            try std.testing.expect((try storage.configure(&patch, .{})).rejected.replayed);
            const observed = try storage.inspectSessionForTesting(reply.accepted.session.slice());
            try std.testing.expectEqual(@as(u64, 1), observed.revision);
            try std.testing.expectEqual(@as(?u64, window), observed.compaction_trigger);
            try command.key.set("unlisted-window");
            try command.configuration.model.value.set("model-not-in-catalog");
            command.configuration.reasoning_effort.state = .explicit_null;
            try command.configuration.compaction_trigger.value.set("999999999");
            try std.testing.expect(try storage.configure(&command, .{}) == .accepted);
        }
    }.run);
}

test "model revisions validate retained effort and compactAt against the new catalog model" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const catalog = @import("../../model_catalog.zig");
            const known = catalog.find(model_capability.default_facts, "gpt-6.1-sol").?;
            var create = try completeConfiguration("switch-catalog-create", "", workspace, "model-a");
            create.configuration.reasoning_effort.state = .value;
            try create.configuration.reasoning_effort.value.set("none");
            var buffer: [20]u8 = undefined;
            try create.configuration.compaction_trigger.value.set(try std.fmt.bufPrint(&buffer, "{d}", .{known.context_window.? + 1}));
            const session = (try storage.configure(&create, .{})).accepted.session;
            var patch: wire_request.ConfigureCommand = .{};
            patch.session = session;
            patch.configuration.model.state = .value;
            try patch.configuration.model.value.set(known.id);
            try patch.key.set("switch-catalog-window");
            const window = try storage.configure(&patch, .{});
            try std.testing.expect(window == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.compact_at_too_large, window.rejected.code);
            try std.testing.expect((try storage.configure(&patch, .{})).rejected.replayed);
            try patch.key.set("switch-catalog-effort");
            patch.configuration.compaction_trigger.state = .value;
            try patch.configuration.compaction_trigger.value.set("100");
            const effort = try storage.configure(&patch, .{});
            try std.testing.expect(effort == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.unsupported_reasoning_effort, effort.rejected.code);
            try patch.key.set("switch-catalog-effort-before-tools");
            patch.configuration.tools = try .of(&.{"unknown"});
            try std.testing.expectEqual(protocol.ConfigurationRejection.unsupported_reasoning_effort, (try storage.configure(&patch, .{})).rejected.code);
            patch.configuration.tools = .{};
            try patch.key.set("switch-catalog-unlisted");
            try patch.configuration.model.value.set("model-b");
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
            const unlisted = try storage.inspectSessionForTesting(session.slice());
            try std.testing.expectEqual(@as(?protocol.ReasoningEffort, .none), unlisted.reasoning_effort);
            try patch.key.set("switch-catalog-listed");
            try patch.configuration.model.value.set(known.id);
            patch.configuration.reasoning_effort.state = .value;
            try patch.configuration.reasoning_effort.value.set("low");
            const listed = try storage.configure(&patch, .{});
            try std.testing.expect(listed == .accepted);
            try std.testing.expectEqual(@as(u64, 3), listed.accepted.revision);
        }
    }.run);
}

test "loaded tools select saved records even after the Host tool set changes or removes them" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var records = comptime testingHostToolRecords(&.{
                .{ .name = "fetch_page", .owner = .mcp, .server = "original", .description = "Original page", .input_schema = "{\"type\":\"object\"}" },
                .{ .name = "other_page", .owner = .mcp, .server = "original", .description = "Other page", .input_schema = "{\"type\":\"object\"}" },
            });
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            const original: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };
            try opening.saveHostToolSet(&storage, &original);
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("loaded-records-create", "", workspace, "model-a");
            create.configuration.tools = try .of(&.{ "fetch_page", "find_tools", "other_page" });
            create.configuration.loaded_tools = try .of(&.{"find_tools"});
            const first = (try storage.configure(&create, .{})).accepted.session;
            try create.key.set("loaded-records-second");
            const second = (try storage.configure(&create, .{})).accepted.session;
            const saved_record = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT t.tool_record_id FROM head_settings s JOIN tool_set_member m ON m.tool_set_id=s.tool_set_id " ++
                "JOIN tool_record t ON t.tool_record_id=m.tool_record_id WHERE s.session_ref=?1 AND t.name='fetch_page'", .{first.slice()});

            const fetch_index = original.find("fetch_page").?;
            var changed_records = records;
            changed_records[fetch_index] = .{ .name = "fetch_page", .owner = .mcp, .server = "replacement", .description = "New page", .input_schema = "{\"type\":\"object\",\"additionalProperties\":false}" };
            var changed_digests = digests;
            changed_digests[fetch_index] = tool_defs.recordDigest(&changed_records[fetch_index]);
            const changed: tool_defs.HostToolSet = .{ .records = &changed_records, .digests = &changed_digests };
            try opening.saveHostToolSet(&storage, &changed);
            var update: wire_request.ConfigureCommand = .{};
            try update.key.set("loaded-records-reworded");
            update.session = first;
            update.configuration.loaded_tools = try .of(&.{ "fetch_page", "find_tools" });
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            const loaded_record = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT t.tool_record_id FROM head_settings s JOIN tool_set_member m ON m.tool_set_id=s.loaded_tool_set_id " ++
                "JOIN tool_record t ON t.tool_record_id=m.tool_record_id WHERE s.session_ref=?1 AND t.name='fetch_page'", .{first.slice()});
            try std.testing.expectEqual(saved_record, loaded_record);
            var expected_detail: tool_set_domain.SelectionDetail = .{};
            const expected_loaded = tool_set_domain.Selection.of(&original, &update.configuration.loaded_tools, &expected_detail).?;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT count(*) FROM head_settings s JOIN tool_set saved ON saved.tool_set_id=s.loaded_tool_set_id WHERE s.session_ref=?1 AND saved.digest=?2", .{ first.slice(), store_testing.Blob{ .bytes = &expected_loaded.digest } }));

            var removed_records: [records.len - 1]tool_defs.Record = undefined;
            @memcpy(removed_records[0..fetch_index], records[0..fetch_index]);
            @memcpy(removed_records[fetch_index..], records[fetch_index + 1 ..]);
            var removed_digests: [removed_records.len][32]u8 = undefined;
            for (&removed_records, &removed_digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            const removed: tool_defs.HostToolSet = .{ .records = &removed_records, .digests = &removed_digests };
            try opening.saveHostToolSet(&storage, &removed);
            try update.key.set("loaded-records-removed");
            update.session = second;
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT count(DISTINCT loaded_tool_set_id) FROM head_settings session WHERE session_ref=?1 OR session_ref=?2", .{ first.slice(), second.slice() }));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "configuration planning preserves sparse defaults and rejection precedence" {
    const WorkspaceRequest = enum { omitted, same, different };
    const InstructionsRequest = enum { omitted, value };
    const SchemaRequest = enum { omitted, value, clear };
    const Actions = struct {
        instructions: ConfigurationContentAction,
        output_schema: configuration_domain.OutputSchemaAction,
    };
    const Case = struct {
        name: []const u8,
        created: bool,
        workspace: WorkspaceRequest,
        model: ?[]const u8 = null,
        empty_tools: bool = false,
        permission: ?[]const u8 = null,
        instructions: InstructionsRequest = .omitted,
        schema: SchemaRequest = .omitted,
        current_revision: u64 = 7,
        expected_rejection: ?protocol.ConfigurationRejection = null,
        expected_actions: ?Actions = null,
        expected_model: []const u8 = "model-a",
        expected_permission: u8 = 0,
        expected_revision: u64 = 8,
    };
    const cases = [_]Case{
        .{
            .name = "new explicit permission",
            .created = true,
            .workspace = .same,
            .model = "model-a",
            .permission = "bypass",
            .expected_actions = .{ .instructions = .default_empty, .output_schema = .clear },
            .expected_permission = 1,
            .expected_revision = 1,
        },
        .{
            .name = "sparse update preserves omitted content",
            .created = false,
            .workspace = .omitted,
            .expected_actions = .{ .instructions = .preserve, .output_schema = .preserve },
        },
        .{
            .name = "explicit update requests imports and clear",
            .created = false,
            .workspace = .same,
            .model = "model-a",
            .empty_tools = true,
            .permission = "bypass",
            .instructions = .value,
            .schema = .clear,
            .expected_actions = .{ .instructions = .import_requested, .output_schema = .clear },
            .expected_model = "model-a",
            .expected_permission = 1,
        },
        .{
            .name = "requested schema imports",
            .created = false,
            .workspace = .omitted,
            .schema = .value,
            .expected_actions = .{ .instructions = .preserve, .output_schema = .import_requested },
        },
        .{
            .name = "Workspace immutability precedes revision exhaustion",
            .created = false,
            .workspace = .different,
            .current_revision = std.math.maxInt(i64),
            .expected_rejection = .workspace_is_immutable,
            .expected_revision = std.math.maxInt(i64),
        },
        .{
            .name = "revision exhaustion follows equal Workspace",
            .created = false,
            .workspace = .same,
            .current_revision = std.math.maxInt(i64),
            .expected_rejection = .revision_exhausted,
            .expected_revision = std.math.maxInt(i64),
        },
    };

    try std.testing.expect(@sizeOf(ConfigurationUpdatePlan) <= 4);
    for (cases) |case| {
        var existing: CurrentConfiguration = .{};
        existing.provider = connection.Name.parse("codex").?;
        try existing.model.set("model-a");
        existing.instructions_id = 11;
        existing.tool_set_id = 1;
        existing.permission_mode = 0;
        existing.output_schema_id = 12;
        existing.revision = case.current_revision;

        var requested: wire_request.Configuration = .{};
        requested.provider.state = .value;
        try requested.provider.value.set("codex");
        if (case.workspace != .omitted) requested.workspace.state = .value;
        if (case.model) |model| {
            requested.model.state = .value;
            try requested.model.value.set(model);
        }
        if (case.empty_tools) {
            requested.tools.state = .value;
            requested.tools.count = 0;
        }
        if (case.permission) |permission| {
            requested.permission_mode.state = .value;
            try requested.permission_mode.value.set(permission);
        }
        if (case.instructions == .value) requested.instructions.state = .value;
        requested.output_schema.state = switch (case.schema) {
            .omitted => .omitted,
            .value => .value,
            .clear => .explicit_null,
        };

        const workspace_matches: ?bool = switch (case.workspace) {
            .omitted => null,
            .same => true,
            .different => false,
        };
        const current: ?*const CurrentConfiguration = if (case.created) null else &existing;
        var next = if (current) |value| value.* else CurrentConfiguration{};
        const plan = configuration_domain.planConfigurationUpdate(current, &requested, workspace_matches, &next);

        if (case.expected_rejection) |expected| {
            std.testing.expect(plan == .rejected) catch |err| {
                std.debug.print("configuration planning case failed: {s}\n", .{case.name});
                return err;
            };
            try std.testing.expectEqual(expected, plan.rejected);
        } else {
            const expected = case.expected_actions.?;
            std.testing.expect(plan == .update) catch |err| {
                std.debug.print("configuration planning case failed: {s}\n", .{case.name});
                return err;
            };
            try std.testing.expectEqual(expected.instructions, plan.update.instructions);
            try std.testing.expectEqual(expected.output_schema, plan.update.output_schema);
        }
        try std.testing.expectEqualStrings(case.expected_model, next.model.slice());
        try std.testing.expectEqual(case.expected_permission, next.permission_mode);
        try std.testing.expectEqual(case.expected_revision, next.revision);
        try std.testing.expectEqual(@as(?u64, if (case.created) null else 11), next.instructions_id);
        try std.testing.expectEqual(@as(?u64, if (case.created) null else 12), next.output_schema_id);
    }
}

test "historical model immutability rejections replay while fresh model switches are accepted" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSession(&storage, "historical-model-initial");
            const initial = try storage.inspectSessionForTesting(session.slice());

            var update: wire_request.ConfigureCommand = .{};
            try update.key.set("historical-model-configure");
            update.session = session;
            update.configuration.model.state = .value;
            try update.configuration.model.value.set("model-b");
            var message: wire_request.MessageCommand = .{};
            try message.key.set("historical-model-message");
            message.session = session;
            message.text = try testingBytesContent(&tmp, "historical-model-body", "a previously refused Message");
            defer message.removeTemporaryContent(std.testing.io) catch unreachable;

            const sequence = try store_testing.queryU64(&storage, "SELECT coalesce(max(command_seq),0)+1 FROM command", .{});
            const configure_digest = update.semanticDigest();
            const message_digest = message.semanticDigest();
            try store_testing.exec(&storage, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) VALUES(?1,1,?2,?3,0,'model_is_immutable',0,0,?4)", .{ update.key.slice(), session.slice(), store_testing.Blob{ .bytes = &configure_digest }, sequence });
            try store_testing.exec(&storage, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) VALUES(?1,2,?2,?3,0,'model_is_immutable',0,0,?4)", .{ message.key.slice(), session.slice(), store_testing.Blob{ .bytes = &message_digest }, sequence + 1 });
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);

            const replay = try storage.configure(&update, .{});
            try std.testing.expect(replay == .rejected and replay.rejected.replayed);
            try std.testing.expectEqualStrings("model_is_immutable", @tagName(replay.rejected.code));
            const unchanged = try storage.inspectSessionForTesting(session.slice());
            try std.testing.expectEqual(initial.revision, unchanged.revision);
            try std.testing.expectEqualStrings(initial.model.slice(), unchanged.model.slice());

            var fresh = update;
            try fresh.key.set("fresh-model-configure");
            const accepted = try storage.configure(&fresh, .{});
            try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed);
            try std.testing.expectEqual(initial.revision + 1, accepted.accepted.revision);
            try std.testing.expectEqualStrings(session.slice(), accepted.accepted.session.slice());
            const old_again = try storage.configure(&update, .{});
            try std.testing.expectEqual(replay, old_again);
            const message_replay = storage.submitMessageWithModel(&message, null, .{});
            try std.testing.expect(message_replay == .rejected and message_replay.rejected.replayed);
            try std.testing.expectEqualStrings("model_is_immutable", @tagName(message_replay.rejected.code));
            try std.testing.expectEqual(message.text.length, message_replay.rejected.content.length);
            try std.testing.expectEqualSlices(u8, &message.text.digest, &message_replay.rejected.content.digest);
            const changed = try storage.inspectSessionForTesting(session.slice());
            try std.testing.expectEqual(accepted.accepted.revision, changed.revision);
            try std.testing.expectEqualStrings("model-b", changed.model.slice());
            try std.testing.expectEqual(@as(u64, 0), changed.pending_messages);
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE accepted=0 AND code='model_is_immutable'", .{}));
        }
    }.run);
}

test "optional setting replay binds each clear across Store reopen" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var clear: wire_request.ConfigureCommand = .{};
            try clear.key.set("clear");
            clear.configuration.metadata.state = .explicit_null;
            {
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var buf: [protocol.max_workspace_bytes]u8 = undefined;
                var create = try completeConfiguration("create", "", try canonicalCwd(std.testing.io, &buf), "model-a");
                defer create.removeTemporaryContent(std.testing.io) catch unreachable;
                create.configuration.metadata = try testingBytesContent(&tmp, "metadata", "{\"id\":\"one\"}");
                create.configuration.compaction_instructions = try testingBytesContent(&tmp, "compact", "keep details");
                clear.session = (try storage.configure(&create, .{})).accepted.session;
                try std.testing.expectEqual(@as(u64, 2), (try storage.configure(&clear, .{})).accepted.revision);
            }
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try std.testing.expect((try storage.configure(&clear, .{})).accepted.replayed);
            var other = clear;
            other.configuration = .{};
            try std.testing.expect(try storage.configure(&other, .{}) == .conflict);
            other.configuration.app_tools.state = .explicit_null;
            try std.testing.expect(try storage.configure(&other, .{}) == .conflict);
            other.configuration = .{ .compaction_instructions = .{ .state = .explicit_null } };
            try std.testing.expect(try storage.configure(&other, .{}) == .conflict);
            const current = (try store_core.readSessionForTesting(&storage, clear.session.slice())).?;
            try std.testing.expect(current.metadata_id == null and current.compaction_instructions_id != null);
            try other.key.set("clear-compact");
            try std.testing.expectEqual(@as(u64, 3), (try storage.configure(&other, .{})).accepted.revision);
            const after = (try store_core.readSessionForTesting(&storage, clear.session.slice())).?;
            try std.testing.expect(after.compaction_instructions_id == null);
        }
    }.run);
}

test "configuration answers replay without reverting newer settings" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var first = try completeConfiguration("first", "", workspace, "model-a");
            const first_reply = try storage.configure(&first, .{});
            try std.testing.expect(first_reply == .accepted);
            try std.testing.expect(first_reply.accepted.created);

            var update: wire_request.ConfigureCommand = .{};
            try update.key.set("update");
            update.session = first_reply.accepted.session;
            update.configuration.tools.state = .value;
            update.configuration.tools.count = 0;
            update.configuration.permission_mode.state = .value;
            try update.configuration.permission_mode.value.set("bypass");
            const update_reply = try storage.configure(&update, .{});
            try std.testing.expect(update_reply == .accepted);
            try std.testing.expectEqual(@as(u64, 2), update_reply.accepted.revision);

            const replay = try storage.configure(&first, .{});
            try std.testing.expect(replay == .accepted);
            try std.testing.expect(replay.accepted.replayed);
            try std.testing.expectEqual(@as(u64, 1), replay.accepted.revision);
            const observation = try storage.inspectSessionForTesting(first_reply.accepted.session.slice());
            try std.testing.expectEqualStrings("model-a", observation.model.slice());
            try std.testing.expectEqual(@as(u64, 2), observation.revision);
            try expectToolSetNames(&storage, observation.tool_set_id, &.{});
            try std.testing.expectEqualStrings("bypass", observation.permission_mode.slice());
            try std.testing.expectEqual(@as(u64, 0), observation.instructions.length);
            var empty_digest: [32]u8 = undefined;
            empty_digest = protocol.contentDigest("");
            try std.testing.expectEqualSlices(u8, &empty_digest, &observation.instructions.digest);
            try std.testing.expect(observation.output_schema == null);

            var reader: ContentReader = undefined;
            reader.open(try storage.openContent(storage.bind(), observation.instructions));
            defer reader.close();
            var content_window: [1]u8 = undefined;
            try std.testing.expectEqual(@as(usize, 0), try reader.read(0, &content_window));
            try std.testing.expectError(error.RangeOutOfBounds, reader.read(1, &content_window));
            try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "first")).status == .accepted);

            first.configuration.tools.state = .value;
            first.configuration.tools.count = 0;
            try std.testing.expect(try storage.configure(&first, .{}) == .conflict);
        }
    }.run);
}

test "explicit native and preset restrictions survive reopen and resumed model requests" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Surface = enum { configure, preset };
            const selections = [_]struct { allowed: []const []const u8, loaded: []const []const u8 }{
                .{ .allowed = &.{}, .loaded = &.{} },
                .{ .allowed = &.{"bash"}, .loaded = &.{"bash"} },
                .{ .allowed = &.{ "bash", "find_tools", "web_search" }, .loaded = &.{ "bash", "find_tools" } },
            };
            for (std.enums.values(Surface)) |surface| for (selections) |selection| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var create: wire_request.ConfigureCommand = .{};
                try create.key.set("restricted-create");
                create.configuration = try shared_fixtures.testingAgentSpec(selection.allowed, "ask");
                create.configuration.provider.state = .value;
                try create.configuration.provider.value.set("codex");
                create.configuration.workspace.state = .value;
                try create.configuration.workspace.value.set(workspace);
                create.configuration.loaded_tools = try .of(selection.loaded);
                var request: wire_request.ConfigureCommand = .{ .key = create.key };
                var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer memory.deinit();
                if (surface == .preset) {
                    request.preset = .{};
                    try request.preset.?.set("reader");
                    const arena = memory.allocator();
                    const bytes = try std.json.Stringify.valueAlloc(arena, .{
                        .connection = "codex",
                        .workspace = workspace,
                        .model = create.configuration.model.value.slice(),
                        .effort = create.configuration.reasoning_effort.value.slice(),
                        .compactAt = 100000,
                        .tools = selection.allowed,
                        .loadedTools = selection.loaded,
                        .permissionMode = "ask",
                    }, .{});
                    const preset = (try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{})).object;
                    try std.testing.expect(try @import("../../core_tools.zig").parseAgentSpec(arena, preset, &create.configuration) == .accepted);
                }
                var session: protocol.Bounded(protocol.session_id_bytes) = .{};
                {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const result = switch (surface) {
                        .configure => try storage.configure(&create, .{}),
                        .preset => try storage.configureWithPreset(&create, &.{ .request_digest = request.presetRequestDigest() }, .{}),
                    };
                    try std.testing.expect(result == .accepted);
                    try session.set(result.accepted.session.slice());
                    const saved = try storage.inspectSessionForTesting(session.slice());
                    try expectToolSetNames(&storage, saved.tool_set_id, selection.allowed);
                    try std.testing.expectEqualStrings("ask", saved.permission_mode.slice());
                    try store_testing.answerTestTurn(&storage, &tmp, session.slice(), "restricted-first", &.{.{ .encoded = "done", .decoded = "done" }});
                }
                {
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    var patch: wire_request.ConfigureCommand = .{};
                    try patch.key.set("restricted-rename");
                    try patch.session.set(session.slice());
                    patch.configuration.label.state = .value;
                    try patch.configuration.label.value.set("Resumed reader");
                    try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                    try store_testing.submitTestMessage(&storage, &tmp, "restricted-resume", "restricted-resume", session.slice(), "continue");
                    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    var view: store_testing.TestingPage = undefined;
                    view.open(&storage, binding);
                    defer view.close();
                    const settings = try shared_fixtures.testSettings(&view);
                    try std.testing.expectEqual(@as(u64, @intCast(selection.loaded.len)), settings.tool_count);
                    var tool: @import("../domain/historical.zig").HistoricalTool = .{};
                    for (selection.loaded) |name| {
                        try std.testing.expect(try view.nextTool(&tool));
                        try std.testing.expectEqualStrings(name, tool.name.slice());
                    }
                    try std.testing.expect(!try view.nextTool(&tool));
                    try std.testing.expectEqualStrings(create.configuration.model.value.slice(), settings.model.slice());
                    try std.testing.expectEqual(@as(?protocol.ReasoningEffort, .low), settings.reasoning_effort);
                    try std.testing.expectEqual(@as(?u64, 100000), settings.compaction_trigger);
                    const resumed = try storage.inspectSessionForTesting(session.slice());
                    try std.testing.expectEqual(@as(u64, 2), resumed.revision);
                    try expectToolSetNames(&storage, resumed.tool_set_id, selection.allowed);
                    const loaded_id = try store_testing.queryU64(&storage, store_testing.head_settings ++ "SELECT coalesce(loaded_tool_set_id,tool_set_id) FROM head_settings session WHERE session_ref=?1", .{session.slice()});
                    try expectToolSetNames(&storage, loaded_id, selection.loaded);
                    try std.testing.expectEqualStrings("ask", resumed.permission_mode.slice());
                }
            };
        }
    }.run);
}

test "core preserves empty and NUL keys while Session references stay canonical" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var command = try completeConfiguration("", "", workspace, "model-a");
            const reply = try storage.configure(&command, .{});
            try std.testing.expect(reply == .accepted);
            const session = reply.accepted.session;
            try std.testing.expect(protocol.validSessionId(session.slice()));
            const observation = try storage.inspectSessionForTesting(session.slice());
            try std.testing.expect(observation.found);
            try std.testing.expectEqualStrings(session.slice(), observation.session.slice());
            try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "")).status == .accepted);

            var update: wire_request.ConfigureCommand = .{};
            try update.key.set("exact\x00key");
            update.session = session;
            const updated = try storage.configure(&update, .{});
            try std.testing.expect(updated == .accepted and !updated.accepted.created);
            try std.testing.expectEqual(@as(u64, 2), updated.accepted.revision);
            try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "exact\x00key")).status == .accepted);
            try std.testing.expect((try storage.configure(&update, .{})).accepted.replayed);

            var invalid = try completeConfiguration("invalid-nul-session", "exact\x00reference", workspace, "model-a");
            const rejected = try storage.configure(&invalid, .{});
            try std.testing.expect(rejected == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.invalid_session_reference, rejected.rejected.code);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            try std.testing.expectEqual(@as(u64, 2), (try storage.inspectSessionForTesting(session.slice())).revision);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a saved missing_settings rejection stays rejected after Session creation" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            var incomplete: wire_request.ConfigureCommand = .{};
            try incomplete.key.set("incomplete");
            const rejected = try storage.configure(&incomplete, .{});
            try std.testing.expect(rejected == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.missing_settings, rejected.rejected.code);

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var complete = try completeConfiguration(
                "complete",
                "",
                workspace,
                "model-a",
            );
            try std.testing.expect(try storage.configure(&complete, .{}) == .accepted);
            const replay = try storage.configure(&incomplete, .{});
            try std.testing.expect(replay == .rejected);
            try std.testing.expect(replay.rejected.replayed);
            try std.testing.expectEqual(rejected.rejected.missing.?.bits, replay.rejected.missing.?.bits);
        }
    }.run);
}

test "capability-required configuration rejects on replacement and replays its saved decision" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var command = try completeConfiguration("capability-guard", "", workspace, "model-a");
            command.require_model = true;

            storage.servedSet().* = protocol.Served{};
            const rejected = try storage.configure(&command, .{});
            try std.testing.expect(rejected == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.model_capability_unavailable, rejected.rejected.code);
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            const replay = try storage.configure(&command, .{});
            try std.testing.expect(replay == .rejected and replay.rejected.replayed);
            try std.testing.expectEqual(rejected.rejected.code, replay.rejected.code);

            var new_key = command;
            try new_key.key.set("capability-guard-next");
            storage.servedSet().* = protocol.servedBuiltIns(.endpoint);
            try std.testing.expect(try storage.configure(&new_key, .{}) == .accepted);
            storage.servedSet().* = protocol.Served{};
            try std.testing.expect((try storage.configure(&new_key, .{})).accepted.replayed);
            var changed_intent = command;
            changed_intent.require_model = false;
            try std.testing.expect(try storage.configure(&changed_intent, .{}) == .conflict);
            try changed_intent.key.set("explicit-offline-config");
            try std.testing.expect(try storage.configure(&changed_intent, .{}) == .accepted);
        }
    }.run);
}

test "failed commit saves neither answer nor partial Session" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var command = try completeConfiguration(
                "commit-fault",
                "",
                workspace,
                "model-a",
            );
            {
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                const reply = try storage.configure(&command, .{ .before_commit = true });
                try std.testing.expect(reply == .infrastructure_failure);
                try storage.close();
            }
            {
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                try std.testing.expect((try store_testing.observeCommandForTesting(&storage, "commit-fault")).status == .absent);
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                try std.testing.expect(try storage.configure(&command, .{}) == .accepted);
            }
        }
    }.run);
}

fn testingLabel(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8) !?[]u8 {
    const bytes = try testingSessionReport(storage, tmp, session, 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer report.deinit();
    const label = report.value.object.get("session").?.object.get("label").?;
    return if (label == .null) null else try std.testing.allocator.dupe(u8, label.string);
}

test "a Label is configured, replayed, cleared and validated like any setting" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);

            var create = try completeConfiguration("label-create", "", workspace, "model-a");
            create.configuration.label.state = .value;
            try create.configuration.label.value.set("Review PR 412");
            const created = try storage.configure(&create, .{});
            try std.testing.expect(created == .accepted);
            const session = created.accepted.session;
            {
                const label = (try testingLabel(&storage, &tmp, session.slice())).?;
                defer std.testing.allocator.free(label);
                try std.testing.expectEqualStrings("Review PR 412", label);
            }
            try std.testing.expect((try storage.configure(&create, .{})).accepted.replayed);
            var changed = create;
            try changed.configuration.label.value.set("Review PR 413");
            try std.testing.expect(try storage.configure(&changed, .{}) == .conflict);

            var relabel: wire_request.ConfigureCommand = .{};
            try relabel.key.set("label-relabel");
            try relabel.session.set(session.slice());
            relabel.configuration.label.state = .value;
            try relabel.configuration.label.value.set("Fix the flaky resize test");
            try std.testing.expectEqual(@as(u64, 2), (try storage.configure(&relabel, .{})).accepted.revision);
            var effort: wire_request.ConfigureCommand = .{};
            try effort.key.set("label-preserved");
            try effort.session.set(session.slice());
            effort.configuration.permission_mode.state = .value;
            try effort.configuration.permission_mode.value.set("ask");
            try std.testing.expect(try storage.configure(&effort, .{}) == .accepted);
            {
                const label = (try testingLabel(&storage, &tmp, session.slice())).?;
                defer std.testing.allocator.free(label);
                try std.testing.expectEqualStrings("Fix the flaky resize test", label);
            }
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM conversation_entry", .{}));
            try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE label IS NOT NULL", .{}));

            var clear: wire_request.ConfigureCommand = .{};
            try clear.key.set("label-clear");
            try clear.session.set(session.slice());
            clear.configuration.label.state = .explicit_null;
            try std.testing.expect(try storage.configure(&clear, .{}) == .accepted);
            try std.testing.expect((try testingLabel(&storage, &tmp, session.slice())) == null);

            for ([_][]const u8{ " ", "two\nlines", "tab\u{2028}separated" }, 0..) |text, index| {
                var refused: wire_request.ConfigureCommand = .{};
                var key_buffer: [32]u8 = undefined;
                try refused.key.set(try std.fmt.bufPrint(&key_buffer, "label-refused-{d}", .{index}));
                try refused.session.set(session.slice());
                refused.configuration.label.state = .value;
                try refused.configuration.label.value.set(text);
                const reply = try storage.configure(&refused, .{});
                try std.testing.expectEqual(protocol.ConfigurationRejection.invalid_label, reply.rejected.code);
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

fn expectNoLabel(view: *store_testing.TestingPage, content: @import("../domain/historical.zig").HistoricalContent, label: []const u8) !void {
    var reader: store_testing.TestingReader = undefined;
    try view.openContent(content, &reader);
    defer reader.close();
    var offset: usize = 0;
    var bytes: [256]u8 = undefined;
    while (offset < content.length) {
        const count = try reader.read(offset, &bytes);
        try std.testing.expect(count > 0);
        try std.testing.expect(std.mem.indexOf(u8, bytes[0..count], label) == null);
        offset += count;
    }
}

test "a Label is never a model input and two Sessions may share one" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const label = "Shared label marker";
            var sessions: [2]protocol.Bounded(protocol.session_id_bytes) = .{ .{}, .{} };
            for (&sessions, [_][]const u8{ "label-share-a", "label-share-b" }) |*session, key| {
                var create = try completeConfiguration(key, "", workspace, "model-a");
                create.configuration.label.state = .value;
                try create.configuration.label.value.set(label);
                const created = try storage.configure(&create, .{});
                try std.testing.expect(created == .accepted);
                try session.set(created.accepted.session.slice());
            }
            try std.testing.expect(!std.mem.eql(u8, sessions[0].slice(), sessions[1].slice()));
            try std.testing.expectError(error.MultiLaneRequiresExistingSession, storage.inspectSessionForTesting(label));
            try store_testing.submitTestMessage(&storage, &tmp, "label-share-msg", "label-share-msg", sessions[0].slice(), "continue");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var view: store_testing.TestingPage = undefined;
            view.open(&storage, binding);
            defer view.close();
            var position: u64 = 0;
            while (try view.nextEntry(position)) |entry| {
                position = entry.position;
                if (entry.content) |content| try expectNoLabel(&view, content, label);
                if (entry.input) |input| {
                    if (input.value.reference != .parts) continue;
                    try view.page.openMessage(input);
                    while (try view.nextMessagePart()) |part| try expectNoLabel(&view, part.content, label);
                }
            }
        }
    }.run);
}

test "definite rejections retain decisions without retaining payloads for configuration; Messages retain input" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var initial = try completeConfiguration("initial", "", workspace, "model-a");
            const created_session_0_reply = try storage.configure(&initial, .{});
            try std.testing.expect(created_session_0_reply == .accepted);
            const created_session_0 = created_session_0_reply.accepted.session;
            try store_testing.withoutForeignKeys(&storage, "UPDATE session_revision SET revision=9223372036854775807 WHERE session_ref=?1", .{created_session_0.slice()});
            try store_testing.exec(&storage, "UPDATE session SET revision=9223372036854775807 WHERE session_ref=?1", .{created_session_0.slice()});

            var unknown_message: wire_request.MessageCommand = .{};
            try unknown_message.key.set("unknown-message");
            try unknown_message.session.set("absent");
            unknown_message.text = try testingContent(&tmp, "unknown-message", 'm', 64 * 1024);
            defer unknown_message.removeTemporaryContent(std.testing.io) catch unreachable;
            const unknown_reply = storage.submitMessageWithModel(&unknown_message, null, .{});
            try std.testing.expect(unknown_reply == .rejected);
            try std.testing.expectEqual(protocol.MessageRejection.unknown_session, unknown_reply.rejected.code);

            var incomplete: wire_request.ConfigureCommand = .{};
            try incomplete.key.set("incomplete");
            incomplete.configuration.instructions = try testingContent(&tmp, "incomplete", 'i', 64 * 1024);
            defer incomplete.removeTemporaryContent(std.testing.io) catch unreachable;
            const incomplete_reply = try storage.configure(&incomplete, .{});
            try std.testing.expect(incomplete_reply == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.missing_settings, incomplete_reply.rejected.code);

            var exhausted: wire_request.ConfigureCommand = .{};
            try exhausted.key.set("exhausted");
            try exhausted.session.set(created_session_0.slice());
            exhausted.configuration.instructions = try testingContent(&tmp, "exhausted", 'e', 64 * 1024);
            defer exhausted.removeTemporaryContent(std.testing.io) catch unreachable;
            const exhausted_reply = try storage.configure(&exhausted, .{});
            try std.testing.expect(exhausted_reply == .rejected);
            try std.testing.expectEqual(protocol.ConfigurationRejection.revision_exhausted, exhausted_reply.rejected.code);

            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, store_testing.content_beside_tools, .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM command cmd JOIN content c ON c.content_id=cmd.primary_content_id WHERE cmd.command_key=?1 AND cmd.kind=2 AND cmd.accepted=0 AND cmd.secondary_content_id IS NULL AND c.byte_length=?2 AND c.digest=?3 AND c.form=0", .{ unknown_message.key.slice(), unknown_message.text.length, store_testing.Blob{ .bytes = &unknown_message.text.digest } }));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE accepted=0 AND kind<>2 AND (primary_content_id IS NOT NULL OR secondary_content_id IS NOT NULL)", .{}));

            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expect(storage.submitMessageWithModel(&unknown_message, null, .{}).rejected.replayed);
            try std.testing.expect((try storage.configure(&incomplete, .{})).rejected.replayed);
            try std.testing.expect((try storage.configure(&exhausted, .{})).rejected.replayed);

            var changed = unknown_message;
            changed.text.digest[0] ^= 1;
            try std.testing.expect(storage.submitMessageWithModel(&changed, null, .{}) == .conflict);
            var retargeted = incomplete;
            try retargeted.session.set("0ther0");
            try std.testing.expect(try storage.configure(&retargeted, .{}) == .conflict);
            var changed_kind: wire_request.MessageCommand = .{};
            try changed_kind.key.set("incomplete");
            try changed_kind.session.set("absent");
            changed_kind.text = unknown_message.text;
            try std.testing.expect(storage.submitMessageWithModel(&changed_kind, null, .{}) == .conflict);
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, store_testing.content_beside_tools, .{}));
        }
    }.run);
}

test "Tools picker saves public choices without resubmitting the Persistent clock" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var served: protocol.Served = .{};
            try served.put(protocol.servedEntry(.codex, .chatgpt_device));
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = served });
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            for ([_][]const u8{ "high", "persistent" }) |effort| {
                var create = try completeConfiguration(effort, "", workspace, "gpt-6.3-astra");
                create.configuration.reasoning_effort.state = .value;
                try create.configuration.reasoning_effort.value.set(effort);
                create.configuration.tools = try .of(&.{ "bash", "find_tools" });
                create.configuration.loaded_tools = try .of(&.{"find_tools"});
                const created = try storage.configure(&create, .{});
                try std.testing.expect(created == .accepted);
                const session = created.accepted.session.slice();
                const bytes = try testingSessionReport(&storage, &tmp, session, 1024 * 1024);
                defer std.testing.allocator.free(bytes);
                const Report = struct { session: struct { tools: []const []const u8, loaded_tools: []const []const u8 } };
                var report = try std.json.parseFromSlice(Report, std.testing.allocator, bytes, .{ .ignore_unknown_fields = true });
                defer report.deinit();
                const allowed = try protocol.ToolsField.of(report.value.session.tools);
                const loaded = try protocol.ToolsField.of(report.value.session.loaded_tools);
                var edit: configuration_admission.ToolEdit = .{};
                try edit.replaceBuiltIns(&allowed, &loaded, .initOne(.find_tools));
                var update: wire_request.ConfigureCommand = .{};
                try update.key.set(session);
                try update.session.set(session);
                update.configuration.tools = edit.allowed;
                update.configuration.loaded_tools = edit.loaded;
                const saved = try storage.configure(&update, .{});
                try std.testing.expect(saved == .accepted);
                try std.testing.expectEqualStrings("bash find_tools", allowed.names.slice());
                try std.testing.expectEqualStrings("find_tools", loaded.names.slice());
                const current = try storage.inspectSessionForTesting(session);
                try expectToolSetNames(&storage, current.tool_set_id, if (std.mem.eql(u8, effort, "persistent")) &.{ "curr_time", "find_tools" } else &.{"find_tools"});
            }
        }
    }.run);
}

test "a child selects independent default tools and its own Persistent clock" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var served: protocol.Served = .{};
            try served.put(protocol.servedEntry(.codex, .chatgpt_device));
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = served });
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const model = "gpt-6.3-astra";
            const efforts = [_][]const u8{ "persistent", "high" };
            for (efforts) |initial| {
                var parent = try completeConfiguration(initial, "", workspace, model);
                parent.configuration.reasoning_effort.state = .value;
                try parent.configuration.reasoning_effort.value.set(initial);
                parent.configuration.tools = try .of(&.{"bash"});
                const created = try storage.configure(&parent, .{});
                try std.testing.expect(created == .accepted);
                for (efforts) |effort| {
                    var command: wire_request.ConfigureCommand = .{};
                    var key: [48]u8 = undefined;
                    try command.key.set(try std.fmt.bufPrint(&key, "child-{s}-{s}", .{ initial, effort }));
                    command.configuration.parent.state = .value;
                    try command.configuration.parent.value.set(created.accepted.session.slice());
                    command.configuration.model.state = .value;
                    try command.configuration.model.value.set(model);
                    command.configuration.reasoning_effort.state = .value;
                    try command.configuration.reasoning_effort.value.set(effort);
                    const child = try storage.configure(&command, .{});
                    try std.testing.expect(child == .accepted);
                    const saved = try storage.inspectSessionForTesting(child.accepted.session.slice());
                    try expectToolSetNames(&storage, saved.tool_set_id, if (std.mem.eql(u8, effort, "persistent")) &.{ "bash", "curr_time" } else &.{"bash"});
                }
            }
        }
    }.run);
}

test "child compaction follows its own connection and refuses ambiguity without a choice" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var parent = try completeConfiguration("inherited-compaction-parent", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            parent.configuration.tools.state = .value;
            parent.configuration.tools.count = 0;
            parent.configuration.tools.names.len = 0;
            for (tool_defs.built_in_tool_set.records) |record| try parent.configuration.tools.insert(record.name);
            const parent_session = (try storage.configure(&parent, .{})).accepted.session;
            var child: wire_request.ConfigureCommand = .{};
            try child.key.set("child-ambiguous");
            child.configuration.parent.state = .value;
            try child.configuration.parent.value.set(parent_session.slice());
            child.configuration.model.state = .value;
            try child.configuration.model.value.set("gpt-6.2-astra");
            const ambiguous = (try storage.configure(&child, .{})).rejected;
            try std.testing.expectEqual(.missing_settings, ambiguous.code);
            try std.testing.expectEqual(0b100, ambiguous.missing.?.bits);
            for ([_][]const u8{ "openai", "codex" }) |provider| {
                try child.key.set(provider);
                child.configuration.provider.state = .value;
                try child.configuration.provider.value.set(provider);
                const result = try storage.configure(&child, .{});
                try std.testing.expect(result == .accepted);
                const observed = try storage.inspectSessionForTesting(result.accepted.session.slice());
                try std.testing.expectEqualStrings(provider, observed.provider.?.slice());
                if (std.mem.eql(u8, provider, "codex")) try std.testing.expectEqual(@as(?u64, 244800), observed.compaction_trigger);
                try std.testing.expectEqualStrings("gpt-6.2-astra", observed.model.slice());
                try std.testing.expect((try storage.configure(&child, .{})).accepted.replayed);
            }
        }
    }.run);
}

test "pathless root creation replays across tool sets for configure and message" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |creating_message| for ([_]?[]const []const u8{ null, &.{}, &.{"web_search"}, &.{"bash"} }) |tools| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var configure: wire_request.ConfigureCommand = .{};
                try configure.key.set("pathless");
                configure.configuration.provider.state = .value;
                try configure.configuration.provider.value.set("codex");
                configure.configuration.model.state = .value;
                try configure.configuration.model.value.set("model-a");
                if (tools) |names| configure.configuration.tools = try .of(names);
                const session = if (creating_message) message: {
                    var message: wire_request.MessageCommand = .{};
                    try message.key.set("pathless");
                    message.configuration = configure.configuration;
                    message.text = try testingBytesContent(&tmp, "pathless-message", "create");
                    defer message.removeTemporaryContent(std.testing.io) catch unreachable;
                    const accepted = storage.submitMessageWithModel(&message, null, .{});
                    try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed);
                    const replay = storage.submitMessageWithModel(&message, null, .{});
                    try std.testing.expect(replay == .accepted and replay.accepted.replayed);
                    try std.testing.expectEqualStrings(accepted.accepted.session.slice(), replay.accepted.session.slice());
                    break :message accepted.accepted.session;
                } else configured: {
                    const accepted = try storage.configure(&configure, .{});
                    try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed);
                    const replay = try storage.configure(&configure, .{});
                    try std.testing.expect(replay == .accepted and replay.accepted.replayed);
                    try std.testing.expectEqualStrings(accepted.accepted.session.slice(), replay.accepted.session.slice());
                    break :configured accepted.accepted.session;
                };
                const observed = try storage.inspectSessionForTesting(session.slice());
                try std.testing.expectEqualStrings("model-a", observed.model.slice());
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_origin", .{}));
            };
        }
    }.run);
}

test "configuration enforces selected connection model policy and replays its answer" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var policy = catalogPolicy("codex", "openai");
            policy.models.allow = &.{"allowed-*"};
            for (storage.servedSet().entries[0..storage.servedSet().len]) |*entry| entry.formats = .{ .policy = &policy };
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var refused = try completeConfiguration("policy-config-refused", "", workspace, "blocked-model");
            const first = try storage.configure(&refused, .{});
            try std.testing.expectEqual(protocol.ConfigurationRejection.model_not_allowed, first.rejected.code);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            var single: protocol.Served = .{};
            var codex = @import("../../provider_route.zig").builtIn(.codex, .endpoint);
            codex.formats = .{ .policy = &policy };
            try single.put(codex);
            storage.servedSet().* = single;
            var defaulted = try completeConfiguration("policy-config-default", "", workspace, "blocked-model");
            defaulted.configuration.provider.state = .omitted;
            const default_reply = try storage.configure(&defaulted, .{});
            try std.testing.expectEqual(protocol.ConfigurationRejection.model_not_allowed, default_reply.rejected.code);
            policy.models.allow = null;
            const replay = try storage.configure(&refused, .{});
            try std.testing.expect(replay.rejected.replayed);
            try std.testing.expectEqual(protocol.ConfigurationRejection.model_not_allowed, replay.rejected.code);
            var allowed = try completeConfiguration("policy-config-allowed", "", workspace, "blocked-model");
            const parent = (try storage.configure(&allowed, .{})).accepted.session;
            policy.models.allow = &.{"allowed-*"};
            var child = try completeConfiguration("policy-config-child", "", workspace, "blocked-model");
            child.configuration.workspace.state = .omitted;
            child.configuration.provider.state = .omitted;
            child.configuration.parent.state = .value;
            try child.configuration.parent.value.set(parent.slice());
            const child_reply = try storage.configure(&child, .{});
            try std.testing.expectEqual(protocol.ConfigurationRejection.model_not_allowed, child_reply.rejected.code);
        }
    }.run);
}

test "Store failure diagnostics retain stage and error without changing replies or cleanup" {
    const FailedBatch = struct {
        fn run(lane: *store_core.Lane, accepted: configuration_domain.AcceptedConfiguration) configuration_domain.ConfigureReply {
            var executor: store_core.BatchExecutor = .{ .lane = lane };
            executor.apply(.lost);
            return .{ .accepted = accepted };
        }
    };
    for ([_]bool{ false, true }) |suppressed| {
        for ([_]enum { configure, rollback, batch }{ .configure, .rollback, .batch }) |stage| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var command = try completeConfiguration("diagnostic-fixture", "", workspace, "model-a");
            const accepted = if (stage == .batch) (try storage.configure(&command, .{})).accepted else null;
            const output = try tmp.dir.createFile(std.testing.io, "diagnostic", .{ .read = true });
            defer output.close(std.testing.io);
            const saved = std.c.dup(2);
            if (saved < 0) return error.SystemResources;
            defer _ = std.c.close(saved);
            if (std.c.dup2(output.handle, 2) < 0) return error.SystemResources;
            defer std.debug.assert(std.c.dup2(saved, 2) >= 0);
            if (suppressed) try std.testing.expect(stderr.tryAcquire());
            defer if (suppressed) stderr.release();

            const reply = switch (stage) {
                .configure => try storage.configure(&command, .{ .before_commit = true }),
                .rollback => try storage.configure(&command, .{ .before_commit = true, .rollback_failure = true }),
                .batch => storage.queue().write(FailedBatch.run, storage.testingLane(), .{accepted.?}),
            };
            try std.testing.expect(reply == .infrastructure_failure);
            try std.testing.expect(storage.isFenced());
            try std.testing.expect(storage.testingLane().shard.batch == .none);
            try std.testing.expectEqual(@as(usize, 0), storage.testingLane().shard.transaction.admitted_len);
            try std.testing.expectEqual(@as(u64, 0), storage.testingLane().shard.transaction.milliseconds);
            try std.testing.expectEqual(stage == .rollback, store_testing.engineOf(storage.testingLane()).inTransaction());
            var bytes: [512]u8 = undefined;
            const count = try output.readPositional(std.testing.io, &.{&bytes}, 0);
            const expected = if (suppressed) "" else switch (stage) {
                .configure => "rui: Store configure transition failed: InjectedCommitFailure\n",
                .rollback => "rui: Store rollback failed: InjectedRollbackFailure\nrui: Store work before the failed rollback ended with: InjectedCommitFailure\nrui: Store rollback failed: BatchAlreadyLost\nrui: Store batch commit failed: CanonicalRollbackFailed\nrui: Store configure transition failed: CanonicalRollbackFailed\n",
                .batch => "rui: Store batch commit failed: CanonicalRollbackFailed\n",
            };
            try std.testing.expectEqualStrings(expected, bytes[0..count]);
        }
    }
}

test "compaction instructions are set at creation, kept, replaced and cleared like any content setting, each change recorded" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const at = "SELECT coalesce((SELECT c.byte_length FROM session_revision i JOIN content c ON c.content_id=i.compaction_instructions_content_id WHERE i.session_ref=?1 AND i.revision=?2),0)";
            const head = "SELECT coalesce((SELECT c.byte_length FROM session s JOIN session_revision i ON i.session_ref=s.session_ref AND i.revision=s.revision JOIN content c ON c.content_id=i.compaction_instructions_content_id WHERE s.session_ref=?1),0)";
            const changes = store_testing.session_changes ++ "SELECT count(*) FROM session_change WHERE session_ref=?1 AND field='compaction_instructions'";

            var create = try completeConfiguration("ledger-create", "", workspace, "model-a");
            create.configuration.compaction_instructions = try testingBytesContent(&tmp, "ledger-create-text", "keep the ledger");
            defer create.removeTemporaryContent(std.testing.io) catch unreachable;
            const created = try storage.configure(&create, .{});
            const session = created.accepted.session;
            try std.testing.expectEqual(@as(u64, 15), try store_testing.queryU64(&storage, head, .{session.slice()}));
            try std.testing.expectEqual(@as(u64, 15), try store_testing.queryU64(&storage, at, .{ session.slice(), 1 }));

            var kept: wire_request.ConfigureCommand = .{};
            try kept.key.set("ledger-kept");
            try kept.session.set(session.slice());
            kept.configuration.label.state = .value;
            try kept.configuration.label.value.set("Map");
            try std.testing.expectEqual(@as(u64, 2), (try storage.configure(&kept, .{})).accepted.revision);
            try std.testing.expectEqual(@as(u64, 15), try store_testing.queryU64(&storage, at, .{ session.slice(), 2 }));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, changes, .{session.slice()}));

            var replaced: wire_request.ConfigureCommand = .{};
            try replaced.key.set("ledger-replaced");
            try replaced.session.set(session.slice());
            replaced.configuration.compaction_instructions = try testingBytesContent(&tmp, "ledger-replaced-text", "keep numbers exact");
            defer replaced.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expectEqual(@as(u64, 3), (try storage.configure(&replaced, .{})).accepted.revision);
            try std.testing.expectEqual(@as(u64, 18), try store_testing.queryU64(&storage, head, .{session.slice()}));
            try std.testing.expectEqual(@as(u64, 15), try store_testing.queryU64(&storage, at, .{ session.slice(), 2 }));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, changes, .{session.slice()}));

            var cleared: wire_request.ConfigureCommand = .{};
            try cleared.key.set("ledger-cleared");
            try cleared.session.set(session.slice());
            cleared.configuration.compaction_instructions.state = .explicit_null;
            try std.testing.expectEqual(@as(u64, 4), (try storage.configure(&cleared, .{})).accepted.revision);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, head, .{session.slice()}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, at, .{ session.slice(), 4 }));
            try std.testing.expectEqual(@as(u64, 18), try store_testing.queryU64(&storage, at, .{ session.slice(), 3 }));
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, changes, .{session.slice()}));
            try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1 AND compaction_instructions_content_id IS NOT NULL", .{session.slice()}));

            var plain = try completeConfiguration("ledger-none", "", workspace, "model-a");
            const other = (try storage.configure(&plain, .{})).accepted.session;
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1 AND compaction_instructions_content_id IS NOT NULL", .{other.slice()}));
        }
    }.run);
}

test "Session metadata is saved per revision, refused unless a flat object of strings, and omitted by default on a child" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            const at = "FROM session_revision m WHERE m.session_ref=?1 AND m.revision=?2";
            const map = "{\"drift/map\":\"1234\"}";
            const moved = "{\"drift/map\":\"5678\",\"drift/wake\":\"w-9\"}";

            var create = try completeConfiguration("metadata-create", "", workspace, "model-a");
            create.configuration.metadata = try testingBytesContent(&tmp, "metadata-create-text", map);
            defer create.removeTemporaryContent(std.testing.io) catch unreachable;
            const root = (try storage.configure(&create, .{})).accepted.session;
            try expectDigestAt(&storage, at, root.slice(), 1, map);

            var update: wire_request.ConfigureCommand = .{};
            try update.key.set("metadata-update");
            try update.session.set(root.slice());
            update.configuration.metadata = try testingBytesContent(&tmp, "metadata-update-text", moved);
            defer update.removeTemporaryContent(std.testing.io) catch unreachable;
            try std.testing.expectEqual(@as(u64, 2), (try storage.configure(&update, .{})).accepted.revision);
            try expectDigestAt(&storage, at, root.slice(), 1, map);
            try expectDigestAt(&storage, at, root.slice(), 2, moved);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, store_testing.session_changes ++ "SELECT count(*) FROM session_change WHERE session_ref=?1 AND field='metadata'", .{root.slice()}));

            inline for (.{ "{\"n\":1}", "{\"o\":{\"a\":\"b\"}}", "[\"a\"]" }, 0..) |bytes, index| {
                var refused: wire_request.ConfigureCommand = .{};
                try refused.key.set("metadata-refused-" ++ std.fmt.comptimePrint("{d}", .{index}));
                try refused.session.set(root.slice());
                refused.configuration.metadata = try testingBytesContent(&tmp, "metadata-refused-text-" ++ std.fmt.comptimePrint("{d}", .{index}), bytes);
                defer refused.removeTemporaryContent(std.testing.io) catch unreachable;
                try std.testing.expectEqual(configuration_admission.Rejection.invalid_metadata, (try storage.configure(&refused, .{})).rejected.code);
            }

            var carried: wire_request.ConfigureCommand = .{};
            try carried.key.set("metadata-child");
            carried.configuration = try shared_fixtures.testingAgentSpec(&.{}, "bypass");
            carried.configuration.parent.state = .value;
            try carried.configuration.parent.value.set(root.slice());
            const child = (try storage.configure(&carried, .{})).accepted.session;
            try expectDigestAt(&storage, at, child.slice(), 1, null);

            var own: wire_request.ConfigureCommand = .{};
            try own.key.set("metadata-own-child");
            own.configuration = try shared_fixtures.testingAgentSpec(&.{}, "bypass");
            own.configuration.parent.state = .value;
            try own.configuration.parent.value.set(root.slice());
            own.configuration.metadata = try testingBytesContent(&tmp, "own-child", map);
            defer own.removeTemporaryContent(std.testing.io) catch unreachable;
            const bare = (try storage.configure(&own, .{})).accepted.session;
            try expectDigestAt(&storage, at, bare.slice(), 1, map);

            var cleared: wire_request.ConfigureCommand = .{};
            try cleared.key.set("metadata-cleared");
            try cleared.session.set(root.slice());
            cleared.configuration.metadata.state = .explicit_null;
            try std.testing.expectEqual(@as(u64, 3), (try storage.configure(&cleared, .{})).accepted.revision);
            try expectDigestAt(&storage, at, root.slice(), 3, null);
            try expectDigestAt(&storage, at, root.slice(), 2, moved);
        }

        fn expectDigestAt(storage: *Store, comptime latest: []const u8, session: []const u8, revision: u64, bytes: ?[]const u8) !void {
            const value = bytes orelse {
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(storage, "SELECT count(*) " ++ latest ++ " AND m.metadata_content_id IS NOT NULL", .{ session, revision }));
                return;
            };
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) " ++ latest ++ " AND (SELECT c.digest FROM content c WHERE c.content_id=m.metadata_content_id)=?3", .{ session, revision, store_testing.Blob{ .bytes = &protocol.contentDigest(value) } }));
        }
    }.run);
}

test "a created Session offers and loads only supported default tools" {
    const can_read_images = @import("../../os/read_image_file.zig").available;
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]protocol.Codec{ .@"openai-responses/2", .@"openai-chat-completions/1" }) |codec| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                try storage.servedSet().put(.{
                    .name = connection.Name.parse("image-offer").?,
                    .label = @import("../../provider_route.zig").Label.parse("Image offer").?,
                    .route = .endpoint,
                    .formats = .{ .fixed = .{ .codec = codec, .web_search = false } },
                });
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var create = try completeConfiguration("image-offer-create", "", workspace, "unlisted-model");
                try create.configuration.provider.value.set("image-offer");
                create.configuration.tools = .{};
                var receipt: @import("../../creation_receipt.zig").Configuration = undefined;
                try std.testing.expect(try storage.configureInto(&create, &receipt, .{}) == .accepted);
                try std.testing.expectEqualStrings(receipt.tools.slice(), receipt.loaded_tools.slice());
                try std.testing.expect(std.mem.indexOf(u8, receipt.tools.slice(), "web_search") == null);
                const offered = std.mem.indexOf(u8, receipt.tools.slice(), "read_image") != null;
                try std.testing.expectEqual(can_read_images and codec != .@"openai-chat-completions/1", offered);
                if (codec == .@"openai-responses/2") {
                    const routes = storage.servedSet();
                    routes.entries[routes.len - 1].formats.fixed.web_search = true;
                    var replay: @import("../../creation_receipt.zig").Configuration = undefined;
                    try std.testing.expect((try storage.configureInto(&create, &replay, .{})).accepted.replayed);
                    try std.testing.expectEqualStrings(receipt.tools.slice(), replay.tools.slice());
                    try std.testing.expectEqualStrings(receipt.loaded_tools.slice(), replay.loaded_tools.slice());

                    try create.key.set("search-offer-create");
                    create.configuration.loaded_tools = try .of(&.{ "bash", "find_tools" });
                    try std.testing.expect(try storage.configureInto(&create, &receipt, .{}) == .accepted);
                    try std.testing.expect(std.mem.indexOf(u8, receipt.tools.slice(), "web_search") != null);
                    try std.testing.expectEqualStrings("bash,find_tools", receipt.loaded_tools.slice());
                }
            }
        }
    }.run);
}

test "child grant bounds later edits independently of parent configuration" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            var served: protocol.Served = .{};
            try served.put(protocol.servedEntry(.codex, .chatgpt_device));
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = served });
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var root = try completeConfiguration("grant-root", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            root.configuration.tools = try .of(&.{ "bash", "find_tools", "timer" });
            root.configuration.loaded_tools = try .of(&.{"find_tools"});
            const parent = (try storage.configure(&root, .{})).accepted.session;
            var create: wire_request.ConfigureCommand = .{};
            try create.key.set("grant-child");
            create.configuration.parent.state = .value;
            try create.configuration.parent.value.set(parent.slice());
            create.configuration.model.state = .value;
            try create.configuration.model.value.set("model-b");
            create.configuration.tools = try .of(&.{ "bash", "find_tools" });
            create.configuration.permission_mode.state = .value;
            try create.configuration.permission_mode.value.set("ask");
            const child = (try storage.configure(&create, .{})).accepted.session;
            var change: wire_request.ConfigureCommand = .{};
            try change.session.set(child.slice());
            try change.key.set("grant-widen");
            change.configuration.tools = try .of(&.{"timer"});
            try std.testing.expectEqual(.tools_not_in_parent, (try storage.configure(&change, .{})).rejected.code);
            try change.key.set("grant-bypass");
            change.configuration.tools = .{};
            change.configuration.permission_mode.state = .value;
            try change.configuration.permission_mode.value.set("bypass");
            try std.testing.expectEqual(.permission_mode_wider_than_parent, (try storage.configure(&change, .{})).rejected.code);
            try change.key.set("grant-loaded");
            change.configuration.permission_mode = .{};
            change.configuration.loaded_tools = try .of(&.{"timer"});
            try std.testing.expectEqual(.loaded_tools_not_in_tools, (try storage.configure(&change, .{})).rejected.code);
            const initial = (try store_core.readSessionForTesting(&storage, child.slice())).?;
            try std.testing.expectEqual(1, initial.revision);
            try std.testing.expect(initial.loaded_tool_set_id == null);
            try change.key.set("grant-parent-narrow");
            try change.session.set(parent.slice());
            change.configuration.loaded_tools = .{};
            change.configuration.tools = try .of(&.{});
            try std.testing.expect((try storage.configure(&change, .{})) == .accepted);
            try change.key.set("grant-narrow");
            try change.session.set(child.slice());
            try std.testing.expect((try storage.configure(&change, .{})) == .accepted);
            try change.key.set("grant-restore");
            change.configuration.tools = create.configuration.tools;
            try std.testing.expect((try storage.configure(&change, .{})) == .accepted);
            const updated = try storage.inspectSessionForTesting(child.slice());
            try expectToolSetNames(&storage, updated.tool_set_id, &.{ "bash", "find_tools" });
            try std.testing.expectEqual(3, updated.revision);
        }
    }.run);
}
