const opening = @import("../opening.zig");
const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const failure_report = @import("../../failure_report.zig");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const tool_defs = @import("../../tools.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const action_domain = @import("../domain/action.zig");
const command_domain = @import("../domain/command.zig");
const content_domain = @import("../domain/content.zig");
const historical_domain = @import("../domain/historical.zig");
const store_testing = @import("../testing.zig");
const history = @import("../history.zig");
const ActionExecutionInput = action_domain.ActionExecutionInput;
const ContentReader = content_domain.ContentReader;
const Faults = store_core.Faults;
const HistoricalSettings = historical_domain.HistoricalSettings;
const TestingPage = store_testing.TestingPage;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const completeMessage = store_testing.completeMessage;
const configureTestSession = store_testing.configureTestSession;
const configureTestSessionWithMode = shared_fixtures.configureTestSessionWithMode;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const submitTestMessage = store_testing.submitTestMessage;
const skills_fixture_domain = @import("../domain/skills.zig");
const RoundMeter = shared_fixtures.RoundMeter;
const TestingCall = shared_fixtures.TestingCall;
const TestingCommits = shared_fixtures.TestingCommits;
const completeSessionStop = shared_fixtures.completeSessionStop;
const expectContent = shared_fixtures.expectContent;
const expectToolSetNames = shared_fixtures.expectToolSetNames;
const round_budgets = shared_fixtures.round_budgets;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const settleTwoActionsForTesting = shared_fixtures.settleTwoActionsForTesting;
const testingAgentSpec = shared_fixtures.testingAgentSpec;
const testingContentReference = shared_fixtures.testingContentReference;
const testingHostToolRecords = shared_fixtures.testingHostToolRecords;
const testingSessionReportWithProfile = shared_fixtures.testingSessionReportWithProfile;

test "core_tools start_agent persists optional borrowed spec content" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("optional-agent-parent", "", workspace, "model-a");
            create.configuration.tools = try .of(&.{"start_agent"});
            const parent = (try storage.configure(&create, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "optional-agent-message", "optional-agent-key", parent.slice(), "start a child");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, model, "optional-agent-call", &.{ .{
                .item_id = "optional-item",
                .name = "start_agent",
                .encoded_call_id = "optional-call",
                .decoded_call_id = "optional-call",
                .encoded_arguments = "{}",
                .decoded_arguments = "{}",
            }, .{
                .item_id = "optional-item-two",
                .name = "start_agent",
                .encoded_call_id = "optional-call-two",
                .decoded_call_id = "optional-call-two",
                .encoded_arguments = "{}",
                .decoded_arguments = "{}",
            }, .{
                .item_id = "optional-item-three",
                .name = "start_agent",
                .encoded_call_id = "optional-call-three",
                .decoded_call_id = "optional-call-three",
                .encoded_arguments = "{}",
                .decoded_arguments = "{}",
            } });
            const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const core_tools = @import("../../core_tools.zig");
            const start = try arena.allocator().create(core_tools.StartAgent);
            const result = try core_tools.checkStartAgent(arena.allocator(), "{\"task\":\"read\",\"attached\":true,\"spec\":{\"model\":\"model-a\",\"effort\":null,\"compactAt\":100000,\"tools\":[],\"permissionMode\":\"ask\",\"instructions\":\"Persist these instructions\",\"outputSchema\":{\"type\":\"object\"}}}", start);
            try std.testing.expect(result == .accepted);
            const Capture = struct {
                child: protocol.Bounded(protocol.session_id_bytes) = .{},
                fn call(context: *anyopaque, admission: Store.MessageAdmission) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.child.set(admission.session) catch unreachable;
                }
            };
            var capture: Capture = .{};
            const choice: Store.ModelConnectionChoice = .{ .model = "model-a", .connection = "codex" };
            try std.testing.expect((try storage.modelConnectionChoice(parent.slice(), "model-a")) == null);
            try std.testing.expectError(error.InjectedCommitFailure, storage.startAgentWithChoice(action.binding, parent.slice(), start.task, start.attached, &start.configuration, null, null, null, choice, .{ .before_commit = true }));
            try std.testing.expect(storage.isFenced());
            try storage.close();
            opened = false;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            try std.testing.expect((try storage.modelConnectionChoice(parent.slice(), "model-a")) == null);
            try std.testing.expect(try storage.startAgentWithChoice(action.binding, parent.slice(), start.task, start.attached, &start.configuration, .{ .context = &capture, .call = Capture.call }, null, null, choice, .{}) == .started);
            const saved = (try storage.modelConnectionChoice(parent.slice(), "model-a")).?;
            try std.testing.expectEqualStrings("codex", saved.slice());
            try std.testing.expect((try storage.modelConnectionChoice(parent.slice(), "other")) == null);
            try std.testing.expect((try storage.modelConnectionChoice(capture.child.slice(), "model-a")) == null);
            const second = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            var reused = try testingAgentSpec(&.{}, "ask");
            reused.provider.state = .value;
            try reused.provider.value.set(saved.slice());
            reused.reasoning_effort.state = .explicit_null;
            reused.model.state = .value;
            try reused.model.value.set("model-a");
            var second_capture: Capture = .{};
            try std.testing.expect(try storage.startAgent(second.binding, parent.slice(), "second child", true, &reused, .{ .context = &second_capture, .call = Capture.call }, .{}) == .started);
            const second_child = (try store_core.readSessionForTesting(&storage, second_capture.child.slice())).?;
            try std.testing.expectEqualStrings(saved.slice(), second_child.provider.slice());
            const third = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            var changed = try testingAgentSpec(&.{}, "ask");
            changed.provider.state = .value;
            try changed.provider.value.set("openai");
            changed.model.state = .value;
            try changed.model.value.set("model-a");
            changed.reasoning_effort.state = .explicit_null;
            const changed_choice: Store.ModelConnectionChoice = .{ .model = "model-a", .connection = "openai" };
            try std.testing.expect(try storage.startAgentWithChoice(third.binding, parent.slice(), "third child", true, &changed, null, null, null, changed_choice, .{}) == .started);
            const updated = (try storage.modelConnectionChoice(parent.slice(), "model-a")).?;
            try std.testing.expectEqualStrings("openai", updated.slice());
            const continuation = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
            try storage.settleModelAttemptFailure(continuation, .{ .uncorrelated = "overflow" }, .context_overflow, .{});
            const compact = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
            try std.testing.expectEqual(historical_domain.ModelOperationKind.compaction, try storage.modelOperationKind(compact));
            try store_testing.settleCompactionForTesting(&storage, &tmp, compact, &.{.compaction});
            const after_compaction = (try storage.modelConnectionChoice(parent.slice(), "model-a")).?;
            try std.testing.expectEqualStrings("openai", after_compaction.slice());
            const child = (try store_core.readSessionForTesting(&storage, capture.child.slice())).?;
            const instructions = try testingContentReference(&storage, @intCast(child.instructions_id.?));
            const schema = try testingContentReference(&storage, @intCast(child.output_schema_id.?));
            try std.testing.expectEqual(@as(u64, "Persist these instructions".len), instructions.length);
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest("Persist these instructions"), &instructions.digest);
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest("{\"type\":\"object\"}"), &schema.digest);
            try storage.close();
            opened = false;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            const reopened = (try storage.modelConnectionChoice(parent.slice(), "model-a")).?;
            try std.testing.expectEqualStrings("openai", reopened.slice());
        }
    }.run);
}

test "first child model refusal reaches the parent after start_agent returns" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("refusal-parent", "", workspace, "model-a");
            create.configuration.tools = try .of(&.{"start_agent"});
            const parent = (try storage.configure(&create, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "refusal-message", "refusal-key", parent.slice(), "start a child");
            const parent_model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, parent_model, "refusal-call", &.{.{
                .item_id = "refusal-item",
                .name = "start_agent",
                .encoded_call_id = "refusal-call",
                .decoded_call_id = "refusal-call",
                .encoded_arguments = "{}",
                .decoded_arguments = "{}",
            }});
            const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const core_tools = @import("../../core_tools.zig");
            const start = try arena.allocator().create(core_tools.StartAgent);
            try std.testing.expect(try core_tools.checkStartAgent(arena.allocator(), "{\"task\":\"read\",\"attached\":true,\"spec\":{\"model\":\"model-a\"}}", start) == .accepted);
            const Capture = struct {
                child: protocol.Bounded(protocol.session_id_bytes) = .{},
                fn call(context: *anyopaque, admission: Store.MessageAdmission) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.child.set(admission.session) catch unreachable;
                }
            };
            var capture: Capture = .{};
            try std.testing.expect(try storage.startAgent(action.binding, parent.slice(), start.task, start.attached, &start.configuration, .{ .context = &capture, .call = Capture.call }, .{}) == .started);
            try std.testing.expect(capture.child.len > 0);
            const child_model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE turn_id=?1 AND session_ref=?2", .{ child_model.turn_id, capture.child.slice() }));
            try storage.settleModelAttemptFailure(child_model, .{ .correlated = .{ .code = "provider_model_unavailable", .request_id = .{}, .report = .ofMessage("selected model unavailable") } }, .ordinary, .{});
            try std.testing.expect(try store_testing.deliverChildEnding(&storage, child_model.turn_id, .{}));
            const content_id = try store_testing.queryU64(&storage, "SELECT content_id FROM admission WHERE session_ref=?1 ORDER BY admission_id DESC LIMIT 1", .{parent.slice()});
            try expectContent(&storage, try testingContentReference(&storage, content_id), "[Rui: this agent's Turn ended without an answer: provider_refused.]\nselected model unavailable\nRefresh model availability with list_models. Ask before changing the selected connection.");
        }
    }.run);
}

test "core_tools start_agent spec refusals fail calls and name the refused setting" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("refused-agent-parent", "", workspace, "model-a");
            create.configuration.tools = try .of(&.{"start_agent"});
            const parent = (try storage.configure(&create, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "refused-agent-message", "refused-agent-key", parent.slice(), "start children");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const cases = .{
                .{ "\"model\":null", "model" },
                .{ "\"model\":\"gpt-6.1-sol\",\"effort\":123", "effort" },
                .{ "\"model\":\"gpt-6.1-sol\",\"compactAt\":0", "compactAt" },
                .{ "\"model\":\"gpt-6.1-sol\",\"tools\":null", "tools" },
                .{ "\"model\":\"gpt-6.1-sol\",\"permissionMode\":\"never\"", "permissionMode" },
                .{ "\"model\":\"gpt-6.1-sol\",\"effort\":\"low\",\"compactAt\":1050001,\"tools\":[],\"permissionMode\":\"ask\"", "compact_at_too_large" },
                .{ "\"model\":\"gpt-6.1-sol\",\"effort\":\"none\",\"compactAt\":1,\"tools\":[],\"permissionMode\":\"ask\"", "unsupported_reasoning_effort" },
            };
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            var calls: [cases.len]TestingCall = undefined;
            var arguments: [cases.len][]const u8 = undefined;
            inline for (cases, 0..) |entry, index| {
                const id = std.fmt.comptimePrint("refused-{d}", .{index});
                const bytes = "{\"task\":\"read\",\"attached\":false,\"spec\":{" ++ entry[0] ++ "}}";
                const encoded = try std.json.Stringify.valueAlloc(arena.allocator(), bytes, .{});
                arguments[index] = bytes;
                calls[index] = .{ .item_id = id, .name = "start_agent", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = bytes };
            }
            try settleCallsForTesting(&storage, &tmp, model, "refused-agent-calls", &calls);
            const core_tools = @import("../../core_tools.zig");
            const start = try arena.allocator().create(core_tools.StartAgent);
            inline for (cases, 0..) |entry, index| {
                const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                const check = try core_tools.checkStartAgent(arena.allocator(), arguments[index], start);
                const expected_reason = switch (check) {
                    .accepted => accepted: {
                        try std.testing.expect(try storage.startAgent(action.binding, parent.slice(), start.task, start.attached, &start.configuration, null, .{}) == .failed);
                        break :accepted "Rui could not start the agent (" ++ entry[1] ++ "). Nothing was started.";
                    },
                    .rejected => |reason| refused: {
                        try std.testing.expect(std.mem.indexOf(u8, reason, entry[1]) != null);
                        try std.testing.expect(try storage.failCoreCall(action.binding, reason, .{}));
                        break :refused reason;
                    },
                };
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='failed' AND c.digest=?2", .{ action.binding.action_id, store_testing.Blob{ .bytes = &protocol.contentDigest(expected_reason) } }));
            }
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
        }
    }.run);
}

test "a start_agent call fails and starts nothing when its key is taken or its task's skill is unreadable, and a started one saves every skill its task bound" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) {
                storage.close() catch unreachable;
            };
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("unstarted-agent-parent", "", workspace, "model-a");
            create.configuration.tools = try .of(&.{"start_agent"});
            const parent = (try storage.configure(&create, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "unstarted-agent-message", "unstarted-agent-key", parent.slice(), "start children");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const arguments = "{\"task\":\"read\",\"attached\":true,\"spec\":{\"model\":\"model-a\",\"effort\":null,\"compactAt\":100000,\"tools\":[],\"permissionMode\":\"ask\"}}";
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const encoded = try std.json.Stringify.valueAlloc(arena.allocator(), arguments, .{});
            var calls: [3]TestingCall = undefined;
            inline for (&calls, 0..) |*call, index| {
                const id = std.fmt.comptimePrint("unstarted-{d}", .{index});
                call.* = .{ .item_id = id, .name = "start_agent", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = arguments };
            }
            try settleCallsForTesting(&storage, &tmp, model, "unstarted-agent-calls", &calls);
            const core_tools = @import("../../core_tools.zig");
            const start = try arena.allocator().create(core_tools.StartAgent);
            const failed_sql = "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='failed' AND c.digest=?2 AND a.outcome_text IS NULL AND a.outcome_completion IS NULL";

            const taken = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            var key_buffer: [64]u8 = undefined;
            try submitTestMessage(&storage, &tmp, "unstarted-agent-taken", try std.fmt.bufPrint(&key_buffer, "rui.core/start_agent/{d}", .{taken.binding.action_id}), parent.slice(), "taken");
            try std.testing.expect(try core_tools.checkStartAgent(arena.allocator(), arguments, start) == .accepted);
            try std.testing.expectError(error.InjectedContentImportFailure, storage.startAgent(taken.binding, parent.slice(), start.task, start.attached, &start.configuration, null, .{ .content_import = true }));
            try storage.close();
            opened = false;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL", .{taken.binding.action_id}));
            try std.testing.expectEqual(taken.binding.action_id, (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action.binding.action_id);
            try std.testing.expect(try core_tools.checkStartAgent(arena.allocator(), arguments, start) == .accepted);
            try std.testing.expect(try storage.startAgent(taken.binding, parent.slice(), start.task, start.attached, &start.configuration, null, .{}) == .failed);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, failed_sql, .{ taken.binding.action_id, store_testing.Blob{ .bytes = &protocol.contentDigest("Rui could not start the agent: its command key is already taken. Nothing was started.") } }));

            const unreadable = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            const diagnostic = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx雪 trailing";
            const captured: skills_fixture_domain.MessageCapture = .{ .failed = .{ .skill = .{ .code = .skill_file_unavailable, .bytes = diagnostic } } };
            try std.testing.expect(try core_tools.checkStartAgent(arena.allocator(), arguments, start) == .accepted);
            try std.testing.expect(try storage.startAgentWithInitialSkills(unreadable.binding, parent.slice(), start.task, start.attached, &start.configuration, null, null, &captured, .{}) == .failed);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, failed_sql, .{ unreadable.binding.action_id, store_testing.Blob{ .bytes = &protocol.contentDigest("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\xe9 Nothing was started.") } }));

            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));

            const bound_call = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            const bound: skills_fixture_domain.MessageCapture = .{ .bound = .{ .skills = &.{ .{ .name = "first", .bytes = "first body" }, .{ .name = "second", .bytes = "second body" } } } };
            try std.testing.expect(try core_tools.checkStartAgent(arena.allocator(), arguments, start) == .accepted);
            try std.testing.expect(try storage.startAgentWithInitialSkills(bound_call.binding, parent.slice(), start.task, start.attached, &start.configuration, null, null, &bound, .{}) == .started);
            const child_sql = "SELECT count(*) FROM context_capture k JOIN admission m ON m.admission_id=k.admission_id JOIN content c ON c.content_id=k.content_id WHERE m.session_ref<>?1 AND k.position=?2 AND k.name=?3 AND c.digest=?4";
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture WHERE kind='skill'", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, child_sql, .{ parent.slice(), @as(u64, 1), "first", store_testing.Blob{ .bytes = &protocol.contentDigest("first body") } }));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, child_sql, .{ parent.slice(), @as(u64, 2), "second", store_testing.Blob{ .bytes = &protocol.contentDigest("second body") } }));
        }
    }.run);
}

test "a start_agent child works in its caller's Workspace with its provider" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(protocol.ReasoningEffort)) |effort| if (effort != .persistent) {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var create = try completeConfiguration("binding-agent-parent", "", workspace, "model-a");
                create.configuration.tools = try .of(&.{ "bash", "start_agent" });
                const parent = (try storage.configure(&create, .{})).accepted.session;
                try submitTestMessage(&storage, &tmp, "binding-agent-message", "binding-agent-key", parent.slice(), "start a child");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCallsForTesting(&storage, &tmp, model, "binding-agent-call", &.{.{
                    .item_id = "binding-item",
                    .name = "start_agent",
                    .encoded_call_id = "binding-call",
                    .decoded_call_id = "binding-call",
                    .encoded_arguments = "{}",
                    .decoded_arguments = "{}",
                }});
                const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                var spec = try testingAgentSpec(&.{"bash"}, "ask");
                try spec.model.value.set("unlisted-effort-model");
                spec.reasoning_effort.state = .value;
                try spec.reasoning_effort.value.set(@tagName(effort));
                try std.testing.expect(try storage.startAgent(action.binding, parent.slice(), "work here", true, &spec, null, .{}) == .started);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE parent_ref=?1 AND workspace=?2 AND provider='codex'", .{ parent.slice(), workspace }));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_revision r JOIN session s ON s.session_ref=r.session_ref WHERE s.parent_ref=?1 AND r.reasoning_effort=?2", .{ parent.slice(), @tagName(effort) }));
            };
        }
    }.run);
}

test "start_agent binds the first request to the selected connection or refuses before creation" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const routes = @import("../../provider_route.zig");
            const connection = @import("../../connection.zig");
            var offline: connection.Connection = undefined;
            offline.name = connection.Name.parse("offline").?;
            var codex: connection.Connection = undefined;
            codex.name = connection.Name.parse("codex").?;
            var served: routes.Served = .{ .configured = &.{ .{ .value = offline, .document = .empty }, .{ .value = codex, .document = .empty } } };
            try served.put(routes.builtIn(.codex, .endpoint));
            var custom = routes.builtIn(.openai, .endpoint);
            custom.name = connection.Name.parse("team").?;
            try served.put(custom);
            for ([_]bool{ true, false }) |attached| {
                const Scenario = struct {
                    requested: ?[]const u8 = null,
                    preset: bool = false,
                    omit_model: bool = false,
                    change_model: bool = false,
                    change_connection: bool = false,
                    withdraw: bool = false,
                    refusal: ?[]const u8 = null,
                };
                const scenarios = [_]Scenario{
                    .{ .omit_model = true },
                    .{ .omit_model = true, .change_model = true },
                    .{ .omit_model = true, .change_connection = true },
                    .{ .omit_model = true, .change_model = true, .change_connection = true },
                    .{ .omit_model = true, .requested = "team", .change_model = true },
                    .{ .omit_model = true, .requested = "team", .preset = true, .change_model = true, .change_connection = true },
                    .{ .preset = true, .change_model = true, .change_connection = true },
                    .{},
                    .{ .requested = "team" },
                    .{ .requested = "team", .preset = true },
                    .{ .requested = "openai", .refusal = "is not configured on this Host" },
                    .{ .requested = "unknown", .refusal = "is not configured on this Host" },
                    .{ .requested = "offline", .preset = true, .refusal = "is configured but unavailable on this Host" },
                    .{ .withdraw = true, .refusal = "is configured but unavailable on this Host" },
                };
                for (scenarios) |scenario| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .served = served });
                    defer storage.close() catch unreachable;
                    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                    var create = try completeConfiguration("routing-parent", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
                    create.configuration.tools = try .of(&.{"start_agent"});
                    const parent = (try storage.configure(&create, .{})).accepted.session;
                    try submitTestMessage(&storage, &tmp, "routing-task", "routing-task", parent.slice(), "start an agent");
                    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    const core_tools = @import("../../core_tools.zig");
                    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer memory.deinit();
                    const arena = memory.allocator();
                    const spec_model: ?[]const u8 = if (scenario.omit_model) null else "gpt-6.1-terra";
                    const effort: ?[]const u8 = if (scenario.omit_model) null else "low";
                    const spec = .{ .model = spec_model, .connection = scenario.requested, .tools = [_][]const u8{}, .permissionMode = "ask", .effort = effort, .compactAt = 100000 };
                    const spec_json = try std.json.Stringify.valueAlloc(arena, spec, .{ .emit_null_optional_fields = false });
                    const presets = [_]core_tools.Preset{.{ .name = "routing", .spec = (try std.json.parseFromSliceLeaky(std.json.Value, arena, spec_json, .{})).object }};
                    const arguments = if (scenario.preset)
                        try std.json.Stringify.valueAlloc(arena, .{ .task = "reply", .attached = attached, .preset = "routing" }, .{})
                    else
                        try std.json.Stringify.valueAlloc(arena, .{ .task = "reply", .attached = attached, .spec = spec }, .{ .emit_null_optional_fields = false });
                    const encoded = try std.json.Stringify.valueAlloc(arena, arguments, .{});
                    try settleCallsForTesting(&storage, &tmp, model, "routing-call", &.{.{
                        .item_id = "item",
                        .name = "start_agent",
                        .encoded_call_id = "call",
                        .decoded_call_id = "call",
                        .encoded_arguments = encoded[1 .. encoded.len - 1],
                        .decoded_arguments = arguments,
                    }});
                    if (scenario.change_model or scenario.change_connection) {
                        var patch: wire_request.ConfigureCommand = .{ .session = parent };
                        try patch.key.set("routing-parent-update");
                        if (scenario.change_model) {
                            patch.configuration.model.state = .value;
                            try patch.configuration.model.value.set("model-b");
                        }
                        if (scenario.change_connection) {
                            patch.configuration.provider.state = .value;
                            try patch.configuration.provider.value.set("team");
                        }
                        try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                    }
                    const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                    const input_bytes = try arena.alloc(u8, @intCast(action.arguments.reference.length));
                    try storage.readCoreArguments(&action, input_bytes);
                    const start = try arena.create(core_tools.StartAgent);
                    try std.testing.expect(try core_tools.checkStartAgentWithPresets(arena, input_bytes, &presets, start) == .accepted);
                    try start.inheritCallingRoute(action.calling_model.slice(), action.calling_connection);
                    if (scenario.withdraw) storage.servedSet().len = 0;
                    const result = try storage.startAgent(action.binding, parent.slice(), start.task, start.attached, &start.configuration, null, .{});
                    const expected = scenario.requested orelse "codex";
                    if (scenario.refusal) |reason| {
                        try std.testing.expectEqual(command_domain.AgentStart.failed, result);
                        try store_testing.expectActionEvidence(&storage, parent.slice(), action.binding.action_id, .unattempted, .{ .primary = .{ .effect = .excluded } });
                        const diagnostic = try std.fmt.allocPrint(arena, "Rui could not start the agent: connection '{s}' {s}. Nothing was started.", .{ expected, reason });
                        const content = try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{action.binding.action_id});
                        try expectContent(&storage, try testingContentReference(&storage, content), diagnostic);
                        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
                        continue;
                    }
                    try std.testing.expectEqual(command_domain.AgentStart.started, result);
                    const first = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
                    var view: TestingPage = undefined;
                    view.open(&storage, first);
                    defer view.close();
                    var settings: HistoricalSettings = undefined;
                    try view.settings(&settings);
                    try std.testing.expectEqualStrings(expected, settings.provider.slice());
                    const expected_model = spec_model orelse "model-a";
                    try std.testing.expectEqualStrings(expected_model, settings.model.slice());
                    if (!start.explicit_model)
                        try std.testing.expectEqual(null, try storage.modelConnectionChoice(parent.slice(), expected_model));
                    try std.testing.expectEqual(attached, settings.parent != null);
                }
            }
        }
    }.run);
}

test "start_agent narrows configured tool names including unloaded MCP members" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var records = comptime testingHostToolRecords(&.{
                .{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a page", .input_schema = "{\"type\":\"object\"}" },
                .{ .name = "other_page", .owner = .mcp, .server = "docs", .description = "Fetch another page", .input_schema = "{\"type\":\"object\"}" },
            });
            var digests: [records.len][32]u8 = undefined;
            for (&records, &digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
            const host_tool_set: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };
            try opening.saveHostToolSet(&storage, &host_tool_set);
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("names-agent-parent", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            create.configuration.tools = try .of(&.{ "fetch_page", "find_tools", "start_agent" });
            create.configuration.loaded_tools = try .of(&.{ "find_tools", "start_agent" });
            const parent = (try storage.configure(&create, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "names-agent-message", "names-agent-key", parent.slice(), "start children");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const cases = [_]struct { names: []const []const u8, refusal: ?[]const u8 = null, remove_tool_set: bool = false }{
                .{ .names = &.{"fetch_page"} },
                .{ .names = &.{ "fetch_page", "start_agent" } },
                .{ .names = &.{} },
                .{ .names = &.{"other_page"}, .refusal = "spec.tools: other_page is not one of your tools. Nothing was started." },
                .{ .names = &.{"bash"}, .refusal = "spec.tools: bash is not one of your tools. Nothing was started." },
                .{ .names = &.{"fetch"}, .refusal = "spec.tools: fetch is not a known tool (unknown_tool). Nothing was started." },
                .{ .names = &.{"fetch_page"}, .remove_tool_set = true, .refusal = "spec.tools: fetch_page is not a known tool (unknown_tool). Nothing was started." },
            };
            var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer memory.deinit();
            const arena = memory.allocator();
            var calls: [cases.len]TestingCall = undefined;
            for (&calls, 0..) |*call, index| {
                const id = try std.fmt.allocPrint(arena, "names-agent-{d}", .{index});
                call.* = .{ .item_id = id, .name = "start_agent", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "{}", .decoded_arguments = "{}" };
            }
            try settleCallsForTesting(&storage, &tmp, model, "names-agent-calls", &calls);
            const Capture = struct {
                child: protocol.Bounded(protocol.session_id_bytes) = .{},
                fn call(context: *anyopaque, admission: Store.MessageAdmission) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.child.set(admission.session) catch unreachable;
                }
            };
            var started: u64 = 0;
            for (cases) |entry| {
                if (entry.remove_tool_set) try opening.saveHostToolSet(&storage, &tool_defs.built_in_tool_set);
                const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                var spec = try testingAgentSpec(entry.names, "ask");
                var capture: Capture = .{};
                const result = try storage.startAgent(action.binding, parent.slice(), "read", true, &spec, .{ .context = &capture, .call = Capture.call }, .{});
                if (entry.refusal) |reason| {
                    try std.testing.expectEqual(command_domain.AgentStart.failed, result);
                    try std.testing.expectEqual(@as(usize, 0), capture.child.len);
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='failed' AND c.digest=?2", .{ action.binding.action_id, store_testing.Blob{ .bytes = &protocol.contentDigest(reason) } }));
                } else {
                    try std.testing.expectEqual(command_domain.AgentStart.started, result);
                    const child = try storage.inspectSessionForTesting(capture.child.slice());
                    try expectToolSetNames(&storage, child.tool_set_id, entry.names);
                    try std.testing.expectEqualStrings("ask", child.permission_mode.slice());
                    try std.testing.expectEqualStrings(create.configuration.workspace.value.slice(), child.workspace.slice());
                    try std.testing.expectEqualStrings("codex", child.provider.?.slice());
                    started += 1;
                }
                try std.testing.expectEqual(1 + started, try store_testing.queryU64(&storage, "SELECT count(*) FROM session", .{}));
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

fn expectFailedOutcomeLine(storage: *Store, action_id: u64, words: []const u8, session: []const u8) !void {
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='failed' AND outcome_text=?2 AND outcome_link_at=?3 AND outcome_link_session=?4 AND outcome_completion=1", .{ action_id, words, @as(u64, words.len), session }));
}

fn expectOutcomeLine(storage: *Store, action_id: u64, words: []const u8, session: []const u8) !void {
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NOT NULL AND outcome_text=?2 AND outcome_link_at=?3 AND outcome_link_session=?4 AND outcome_completion=1", .{ action_id, words, @as(u64, words.len), session }));
}

test "session message writer covers message_agent start_agent and ending with wake and refusal" {
    const owner = @embedFile("../domain/sourced_input.zig");
    const callers = @embedFile("../domain/command.zig");
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, owner, "a.write(admit_message,"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, owner, "a.write(admit_sent_message,"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, owner, "a.identity(.admission_id)"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, callers, "INSERT INTO admission"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, callers, "sourced_input.queue("));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, callers, "try admitFromSession("));
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Source = enum { message_agent, start_agent, ending };
            inline for (std.enums.values(Source)) |source| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var path: [protocol.max_workspace_bytes]u8 = undefined;
                var create = try completeConfiguration("writer-source", "", try canonicalCwd(std.testing.io, &path), "model-a");
                create.configuration.tools = try .of(&.{ "bash", "message_agent", "start_agent" });
                create.configuration.permission_mode.state = .value;
                try create.configuration.permission_mode.value.set("bypass");
                const sender = (try storage.configure(&create, .{})).accepted.session;
                var receiver = try configureTestSession(&storage, "writer-target");
                if (source == .message_agent) {
                    var stop = try completeSessionStop("writer-target-stop", receiver.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                }
                if (source == .ending) try store_testing.attach(&storage, receiver.slice(), sender.slice());
                try submitTestMessage(&storage, &tmp, "writer-task", "writer-task", sender.slice(), "send");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const text = "writer's saved content";
                var key_buffer: [128]u8 = undefined;
                var key: []const u8 = undefined;
                var action: action_domain.CoreActionInput = undefined;
                if (source == .ending) {
                    try settleItemsForTesting(&storage, &tmp, model, &.{"{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"writer's saved content\"}]}"}, text);
                    const mail = (try storage.nextDelivery()).?;
                    key = try std.fmt.bufPrint(&key_buffer, "{s}", .{mail.local_key.slice()});
                } else {
                    const name = @tagName(source);
                    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer arena.deinit();
                    var calls: [2]TestingCall = undefined;
                    for (&calls, [_][]const u8{ "send", "missing" }, [_][]const u8{ receiver.slice(), "zzzzzz" }) |*call, id, target| {
                        call.* = if (source == .message_agent) try shared_fixtures.messageCall(arena.allocator(), id, .{ .id = target, .text = text }) else .{
                            .item_id = id,
                            .name = name,
                            .encoded_call_id = id,
                            .decoded_call_id = id,
                            .encoded_arguments = "{}",
                            .decoded_arguments = "{}",
                        };
                    }
                    try settleCallsForTesting(&storage, &tmp, model, "writer-core-calls", &calls);
                    action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                    key = try std.fmt.bufPrint(&key_buffer, "rui.core/{s}/{d}", .{ name, action.binding.action_id });
                }
                var wake: std.Io.Event = .unset;
                storage.commitWake().store(&wake, .release);
                defer storage.commitWake().store(null, .release);
                var commits: TestingCommits = .{};
                switch (source) {
                    .message_agent => {
                        const sent = try storage.sendAgentMessage(action.binding, receiver.slice(), .{});
                        try std.testing.expect(wake.isSet());
                        wake.reset();
                        const mail = (try storage.nextDeliveryOnPair(sent.queued)).?;
                        try std.testing.expectEqual(.applied, try store_testing.applyMessage(&storage, &mail, null, .{}));
                        try std.testing.expect(wake.isSet());
                        wake.reset();
                        try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));
                        try expectOutcomeLine(&storage, action.binding.action_id, "Messaged ", receiver.slice());
                        const constraint_error = if (case.engine == .mysql) error.MysqlFixtureFailed else error.StatementFailed;
                        try std.testing.expectError(constraint_error, store_testing.exec(&storage, "UPDATE action_operation SET outcome_completion=NULL WHERE action_id=?1", .{action.binding.action_id}));
                        try std.testing.expectError(constraint_error, store_testing.exec(&storage, "UPDATE action_operation SET outcome_completion=2 WHERE action_id=?1", .{action.binding.action_id}));
                        const report_bytes = try testingSessionReportWithProfile(&storage, &tmp, sender.slice(), 256 * 1024, .current);
                        defer std.testing.allocator.free(report_bytes);
                        var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, report_bytes, .{});
                        defer report.deinit();
                        const resolved = report.value.object.get("actions").?.object.get("resolved").?.array.items;
                        const presentation = resolved[0].object.get("presentation").?.object;
                        const line = presentation.get("line").?.object;
                        try std.testing.expectEqualStrings("sent", presentation.get("sign").?.string);
                        try std.testing.expectEqualStrings("Messaged ", line.get("before").?.string);
                        try std.testing.expectEqualStrings(receiver.slice(), line.get("peer").?.object.get("session").?.string);
                    },
                    .start_agent => {
                        var spec = try testingAgentSpec(&.{"message_agent"}, "bypass");
                        try std.testing.expectEqual(command_domain.AgentStart.started, try storage.startAgent(action.binding, sender.slice(), text, true, &spec, commits.callback(), .{}));
                        try receiver.set(commits.calls[0].session.slice());
                        try expectOutcomeLine(&storage, action.binding.action_id, "Started ", receiver.slice());
                    },
                    .ending => try std.testing.expect(try store_testing.deliverChildEnding(&storage, model.turn_id, .{})),
                }
                try std.testing.expect(wake.isSet());
                if (source == .start_agent) {
                    try std.testing.expectEqual(@as(usize, 1), commits.count);
                    try std.testing.expect(commits.calls[0].from_peer);
                    try std.testing.expectEqualStrings(receiver.slice(), commits.calls[0].session.slice());
                }
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission m JOIN content c ON c.content_id=m.content_id WHERE m.command_key=?1 AND m.session_ref=?2 AND m.sender_session_ref=?3 AND c.digest=?4", .{ key, receiver.slice(), sender.slice(), store_testing.Blob{ .bytes = &protocol.contentDigest(text) } }));
                const content_id = try store_testing.queryU64(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key=?1", .{key});
                try expectContent(&storage, try testingContentReference(&storage, content_id), text);
                try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT next_position-1 FROM session_state WHERE session_ref=?1", .{receiver.slice()}), try store_testing.queryU64(&storage, "SELECT m.admission_position FROM admission m WHERE m.command_key=?1", .{key}));
                if (source == .message_agent) {
                    const missing = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                    try std.testing.expect(try storage.sendAgentMessage(missing.binding, "zzzzzz", .{}) == .failed);
                    const api = @import("../../diagnostic_read.zig");
                    var request: api.Request = .{ .selector = .{ .one = .{ .action = .{ .id = missing.binding.action_id, .occurrence = 0, .edge = .unattempted } } } };
                    try request.session.set(sender.slice());
                    var page: api.Page = undefined;
                    try storage.readDiagnostics(&request, &page);
                    try std.testing.expectEqual(1, page.count);
                    try std.testing.expectEqual(.excluded, page.rows[0].evidence.?.primary.effect);
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NOT NULL AND outcome_text IS NULL AND outcome_link_at IS NULL AND outcome_link_session IS NULL AND outcome_completion IS NULL", .{missing.binding.action_id}));
                }
            }
        }
    }.run);
}

test "core call writes roll back on injected faults and save every bound skill" {
    try store_testing.forEachEngine(struct {
        fn reopen(case: *store_testing.Case, storage: *Store, tmp: *std.testing.TmpDir, opened: *bool) !void {
            try storage.close();
            opened.* = false;
            try store_testing.testingStore(case, storage, tmp, std.testing.io);
            opened.* = true;
        }

        fn expectSkills(storage: *Store, session: []const u8, comptime names: []const []const u8) !void {
            try std.testing.expectEqual(@as(u64, names.len), try store_testing.queryU64(storage, "SELECT count(*) FROM context_capture k JOIN admission m ON m.admission_id=k.admission_id WHERE m.session_ref=?1", .{session}));
            inline for (names, 1..) |name, position| {
                const content_id = try store_testing.queryU64(storage, "SELECT k.content_id FROM context_capture k JOIN admission m ON m.admission_id=k.admission_id WHERE m.session_ref=?1 AND k.position=?2 AND k.name=?3", .{ session, @as(u64, position), name });
                try expectContent(storage, try testingContentReference(storage, content_id), name ++ " body");
            }
        }

        fn stop(storage: *Store, key: []const u8, session: []const u8) !void {
            var command = try completeSessionStop(key, session);
            try std.testing.expect(storage.stopSession(&command, .{}) == .accepted);
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) {
                storage.close() catch unreachable;
            };
            var path: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("faults-sender", "", try canonicalCwd(std.testing.io, &path), "model-a");
            create.configuration.tools = try .of(&.{"message_agent"});
            create.configuration.permission_mode.state = .value;
            try create.configuration.permission_mode.value.set("bypass");
            const sender = (try storage.configure(&create, .{})).accepted.session;
            const receiver = try configureTestSession(&storage, "faults-receiver");
            const root = try configureTestSession(&storage, "faults-root");
            try store_testing.attach(&storage, root.slice(), sender.slice());
            try submitTestMessage(&storage, &tmp, "faults-task", "faults-task", sender.slice(), "send");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var arguments_buffer: [128]u8 = undefined;
            const arguments = try std.fmt.bufPrint(&arguments_buffer, "{{\"id\":\"{s}\",\"text\":\"hello\"}}", .{receiver.slice()});
            var encoded_buffer: [192]u8 = undefined;
            const encoded = try std.fmt.bufPrint(&encoded_buffer, "{{\\\"id\\\":\\\"{s}\\\",\\\"text\\\":\\\"hello\\\"}}", .{receiver.slice()});
            const names = [_][]const u8{ "send", "fail", "succeed", "detail", "taken", "before-stop", "cancelled" };
            var calls: [names.len]TestingCall = undefined;
            for (&calls, names) |*call, name| call.* = .{ .item_id = name, .name = "message_agent", .encoded_call_id = name, .decoded_call_id = name, .encoded_arguments = encoded, .decoded_arguments = arguments };
            try settleCallsForTesting(&storage, &tmp, model, "faults-calls", &calls);
            const injected = [_]struct { Faults, anyerror }{
                .{ .{ .content_import = true }, error.InjectedContentImportFailure },
                .{ .{ .before_commit = true }, error.InjectedCommitFailure },
            };

            const bound: skills_fixture_domain.MessageCapture = .{ .bound = .{ .skills = &.{ .{ .name = "first", .bytes = "first body" }, .{ .name = "second", .bytes = "second body" } } } };
            const send = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            try std.testing.expectError(error.InjectedCommitFailure, storage.sendAgentMessage(send.binding, receiver.slice(), .{ .before_commit = true }));
            try reopen(case, &storage, &tmp, &opened);
            try std.testing.expectEqual(send.binding, try shared_fixtures.nextMessageAgent(&storage));
            const sent = try storage.sendAgentMessage(send.binding, receiver.slice(), .{});
            try reopen(case, &storage, &tmp, &opened);
            const queued = (try storage.nextDeliveryOnPair(sent.queued)).?;
            for (injected) |fault| for ([_]?*const skills_fixture_domain.MessageCapture{ null, &bound }) |captured| {
                try std.testing.expectError(fault[1], store_testing.applyMessage(&storage, &queued, captured, fault[0]));
                try reopen(case, &storage, &tmp, &opened);
                try std.testing.expect(try storage.readReceipt(&queued) == null);
                try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{receiver.slice()}));
                try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM context_capture WHERE kind='skill'", .{}));
                try std.testing.expect(send.binding.action_id != (try shared_fixtures.nextMessageAgent(&storage)).action_id);
            };
            try std.testing.expectEqual(.applied, try store_testing.applyMessage(&storage, &queued, &bound, .{}));
            try reopen(case, &storage, &tmp, &opened);
            try std.testing.expectEqual(.replayed, try store_testing.applyMessage(&storage, &queued, null, .{}));
            const saved = (try storage.readReceipt(&queued)).?;
            for (injected) |fault| {
                try std.testing.expectError(fault[1], storage.recordReceipt(saved, fault[0]));
                try reopen(case, &storage, &tmp, &opened);
                try std.testing.expect((try storage.readReceipt(&queued)).?.reply.accepted);
            }
            try std.testing.expect(try storage.recordReceipt(saved, .{}));
            try std.testing.expect(try storage.recordReceipt(saved, .{}));
            try expectSkills(&storage, receiver.slice(), &.{ "first", "second" });

            const Resolution = struct { code: []const u8, result: []const u8 };
            inline for (.{ Resolution{ .code = "failed", .result = "the call failed" }, Resolution{ .code = "succeeded", .result = "the call succeeded" } }) |expected| {
                const resolve = if (comptime std.mem.eql(u8, expected.code, "failed")) Store.failCoreCall else Store.succeedCoreCall;
                const call = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                for (injected) |fault| {
                    try std.testing.expectError(fault[1], resolve(&storage, call.binding, expected.result, fault[0]));
                    try reopen(case, &storage, &tmp, &opened);
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL", .{call.binding.action_id}));
                }
                try std.testing.expect(try resolve(&storage, call.binding, expected.result, .{}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code=?2", .{ call.binding.action_id, expected.code }));
                const result_id = try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{call.binding.action_id});
                try expectContent(&storage, try testingContentReference(&storage, result_id), expected.result);
            }

            const detail = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            const long_diagnostic = "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx雪 trailing";
            const failed_capture: skills_fixture_domain.MessageCapture = .{ .failed = .{ .skill = .{ .code = .skill_file_unavailable, .bytes = long_diagnostic } } };
            const refusal = try storage.sendAgentMessage(detail.binding, receiver.slice(), .{});
            const refused = (try storage.nextDeliveryOnPair(refusal.queued)).?;
            try std.testing.expectEqual(.applied, try store_testing.applyMessage(&storage, &refused, &failed_capture, .{}));
            try reopen(case, &storage, &tmp, &opened);
            try std.testing.expectEqual(.replayed, try store_testing.applyMessage(&storage, &refused, &bound, .{}));
            const decision = (try storage.readReceipt(&refused)).?;
            try std.testing.expectEqualStrings("skill_file_unavailable", decision.reply.reply_code.?.slice());
            try std.testing.expectEqualStrings(long_diagnostic[0..120], decision.reply.diagnostic.?.slice());
            try std.testing.expect(try storage.recordReceipt(decision, .{}));
            try expectFailedOutcomeLine(&storage, detail.binding.action_id, "Messaged ", receiver.slice());
            const detail_digest = protocol.contentDigest("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\xe9 Nothing was sent.");
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='failed' AND c.digest=?2", .{ detail.binding.action_id, store_testing.Blob{ .bytes = &detail_digest } }));

            const taken = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            var key_buffer: [128]u8 = undefined;
            const key = try std.fmt.bufPrint(&key_buffer, "rui.core/message_agent/{d}", .{taken.binding.action_id});
            try store_testing.exec(&storage, "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) VALUES(?1,2,?2,?3,1,'',0,0,1000000)", .{ key, receiver.slice(), store_testing.Blob{ .bytes = &protocol.contentDigest("taken") } });
            const collision = try storage.sendAgentMessage(taken.binding, receiver.slice(), .{});
            const occupied = (try storage.nextDeliveryOnPair(collision.queued)).?;
            try std.testing.expect(try storage.readReceipt(&occupied) == null);
            try std.testing.expectEqual(.applied, try store_testing.applyMessage(&storage, &occupied, &failed_capture, .{}));
            try std.testing.expectEqual(.replayed, try store_testing.applyMessage(&storage, &occupied, null, .{}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1 AND code='command_key_taken' AND accepted=0", .{occupied.key.slice()}));
            try std.testing.expect(try storage.acknowledgeDelivery(&occupied, .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{receiver.slice()}));
            try expectFailedOutcomeLine(&storage, taken.binding.action_id, "Messaged ", receiver.slice());
            const taken_id = try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1 AND resolution_code='failed'", .{taken.binding.action_id});
            try expectContent(&storage, try testingContentReference(&storage, taken_id), "Rui could not send this Message: its command key is already taken. Nothing was sent.");

            const early = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            try stop(&storage, "faults-root-stop", root.slice());
            const mail = (try storage.nextDelivery()).?;
            try std.testing.expectEqualStrings(sender.slice(), mail.target());
            try std.testing.expect(try storage.failCoreCall(early.binding, "before receipt", .{}));
            const late = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL", .{late.binding.action_id}));
            try std.testing.expectEqual(.applied, storage.receiveStop(&mail, .{}));
            try std.testing.expectError(error.StaleActionAttemptBinding, storage.failCoreCall(late.binding, "too late", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='failed'", .{early.binding.action_id}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code='cancelled'", .{late.binding.action_id}));
            try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));

            try stop(&storage, "faults-receiver-stop", receiver.slice());
            try std.testing.expect(try store_testing.deliverChildEnding(&storage, model.turn_id, .{}));
            const parent = try configureTestSession(&storage, "faults-parent");
            const child = try configureTestSession(&storage, "faults-child");
            try store_testing.attach(&storage, parent.slice(), child.slice());
            try submitTestMessage(&storage, &tmp, "faults-child-task", "faults-child-task", child.slice(), "answer");
            const child_model = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
            try settleItemsForTesting(&storage, &tmp, child_model, &.{"{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"saved answer\"}]}"}, "saved answer");
            const ending_bound: skills_fixture_domain.MessageCapture = .{ .bound = .{ .skills = &.{ .{ .name = "third", .bytes = "third body" }, .{ .name = "fourth", .bytes = "fourth body" } } } };
            for (injected) |fault| for ([_]?*const skills_fixture_domain.MessageCapture{ null, &ending_bound }) |captured| {
                try std.testing.expectError(fault[1], store_testing.deliverChildEndingBound(&storage, child_model.turn_id, captured, fault[0]));
                try reopen(case, &storage, &tmp, &opened);
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
            };
            try std.testing.expect(try store_testing.deliverChildEndingBound(&storage, child_model.turn_id, &ending_bound, .{}));
            try expectSkills(&storage, parent.slice(), &.{ "third", "fourth" });
            try std.testing.expect(!try store_testing.deliverChildEndingBound(&storage, child_model.turn_id, &ending_bound, .{}));
        }
    }.run);
}

test "child ending Message includes bounded provider report done answer and quiet parent stop" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Ending = enum { failed, provider_refused, out_of_quota, done, deleted, stopped, quiet };
            inline for (std.enums.values(Ending)) |ending| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const parent = try configureTestSession(&storage, "report-parent");
                const child = try configureTestSession(&storage, "report-child");
                try store_testing.attach(&storage, parent.slice(), child.slice());
                try submitTestMessage(&storage, &tmp, "report-task", "report-task", child.slice(), "answer");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                var report: failure_report.Report = .{};
                for ([_]*failure_report.Part{ &report.code, &report.message }) |part| {
                    part.text.len = failure_report.max_part_bytes;
                    @memset(part.text.bytes[0..part.text.len], 'r');
                    part.cut = true;
                }
                var joined_report: [protocol.max_report_bytes]u8 = undefined;
                const report_text = report.joined(&joined_report);
                if (ending == .done or ending == .deleted) {
                    try settleItemsForTesting(&storage, &tmp, model, &.{"{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"saved answer\"}]}"}, "saved answer");
                    if (ending == .deleted) {
                        const answer = try store_testing.queryU64(&storage, "SELECT outcome_content_id FROM turn WHERE turn_id=?1", .{model.turn_id});
                        if (storage.kind() == .mysql) try store_testing.withoutForeignKeys(&storage, "UPDATE content SET head=NULL WHERE content_id=?1", .{answer});
                        try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{answer});
                        const mail = (try storage.nextDelivery()).?;
                        try std.testing.expectEqual(model.turn_id, mail.row.cause_position.get());
                        try std.testing.expectEqual(null, mail.ending.?.answer);
                    }
                } else if (ending == .stopped) {
                    var stop = try completeSessionStop("report-child-stop", child.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                } else if (ending == .quiet) {
                    var stop = try completeSessionStop("report-parent-stop", parent.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    const owed = (try storage.nextDelivery()).?;
                    try store_testing.deliverStop(&storage, &owed);
                } else {
                    try storage.settleModelAttemptFailure(model, .{ .correlated = .{ .code = switch (ending) {
                        .failed => "malformed_provider_output",
                        .out_of_quota => "provider_quota",
                        else => "provider_http_400",
                    }, .request_id = .{}, .report = report } }, .ordinary, .{});
                }
                try std.testing.expect(try store_testing.deliverChildEnding(&storage, model.turn_id, .{}));
                try std.testing.expect(!try store_testing.deliverChildEnding(&storage, model.turn_id, .{}));
                const count = try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()});
                try std.testing.expectEqual(@as(u64, if (ending == .quiet) 0 else 1), count);
                if (ending != .quiet) {
                    const content_id = try store_testing.queryU64(&storage, "SELECT content_id FROM admission WHERE session_ref=?1", .{parent.slice()});
                    if (ending == .deleted) {
                        try expectContent(&storage, try testingContentReference(&storage, content_id), "[Rui: this agent's answer is unavailable.]");
                        try std.testing.expect(!storage.isFenced());
                    } else if (ending == .done) {
                        try expectContent(&storage, try testingContentReference(&storage, content_id), "saved answer");
                        try std.testing.expectEqual(content_id, try store_testing.queryU64(&storage, "SELECT outcome_content_id FROM turn WHERE turn_id=?1", .{model.turn_id}));
                    } else {
                        var expected: [96 + protocol.max_report_bytes]u8 = undefined;
                        const text = try std.fmt.bufPrint(&expected, "[Rui: this agent's Turn ended without an answer: {s}.]{s}{s}", .{ @tagName(ending), if (ending == .stopped) "" else "\n", if (ending == .stopped) "" else report_text });
                        var reader: ContentReader = undefined;
                        reader.open(try storage.openContent(try testingContentReference(&storage, content_id)));
                        defer reader.close();
                        var actual: [96 + protocol.max_report_bytes]u8 = undefined;
                        const length = try reader.read(0, &actual);
                        try std.testing.expectEqualStrings(text, actual[0..length]);
                        try std.testing.expectEqual(@as(usize, 0), try reader.read(length, &actual));
                    }
                }
            }
        }
    }.run);
}

test "child ending receipt commits Activity and relay once and wakes only for independent results across recovery" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Ending = enum { done, failed, stopped, quiet, root };
            inline for (std.enums.values(Ending)) |ending| {
                errdefer std.debug.print("ending case {s} failed\n", .{@tagName(ending)});
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                var opened = true;
                defer if (opened) {
                    storage.close() catch unreachable;
                };
                const ancestor = try configureTestSession(&storage, "once-ancestor");
                const parent = try configureTestSession(&storage, "once-parent");
                const child = try configureTestSession(&storage, "once-child");
                try store_testing.attach(&storage, ancestor.slice(), parent.slice());
                if (ending != .root) try store_testing.attach(&storage, parent.slice(), child.slice());
                try submitTestMessage(&storage, &tmp, "once-task", "once-task", child.slice(), "answer");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                if (ending == .done or ending == .root) {
                    try settleItemsForTesting(&storage, &tmp, model, &.{"{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"saved answer\"}]}"}, "saved answer");
                } else if (ending == .failed) {
                    const report = "saved failure";
                    try storage.settleModelAttemptFailure(model, .{ .correlated = .{ .code = "malformed_provider_output", .request_id = .{}, .report = .ofMessage(report) } }, .ordinary, .{});
                } else {
                    var stop = try completeSessionStop("once-stop", if (ending == .quiet) parent.slice() else child.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    if (ending == .quiet) {
                        const owed = (try storage.nextDelivery()).?;
                        try store_testing.deliverStop(&storage, &owed);
                    }
                }
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE kind='ending'", .{}));
                try storage.close();
                opened = false;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                opened = true;
                if (ending == .root) {
                    try std.testing.expect(try storage.nextDelivery() == null);
                    continue;
                }
                const mail = (try storage.nextDelivery()).?;
                try std.testing.expect(mail.row.kind == .ending);
                try std.testing.expectEqual(model.turn_id, mail.row.cause_position.get());
                try std.testing.expectEqualStrings(parent.slice(), mail.target());
                try std.testing.expectError(error.InjectedCommitFailure, storage.receiveEnding(&mail, null, .{ .before_commit = true }));
                try storage.close();
                opened = false;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                opened = true;
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE kind='ending'", .{}));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1", .{mail.key.slice()}));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE kind='event'", .{}));
                try std.testing.expect(!try storage.acknowledgeDelivery(&mail, .{}));
                try std.testing.expect(try storage.receiveEnding(&mail, null, .{}) == .applied);
                try storage.close();
                opened = false;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                opened = true;
                try std.testing.expect(try storage.receiveEnding(&mail, null, .{}) == .replayed);
                try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key=?1", .{mail.key.slice()}));
                try std.testing.expectEqual(@as(u64, if (ending == .quiet) 0 else 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE kind='ending' AND target_ref=?1 AND source_id=?2 AND position IS NOT NULL", .{ parent.slice(), model.turn_id }));
                const hop = (try storage.nextDelivery()).?;
                try std.testing.expect(hop.row.kind == .event);
                try std.testing.expectEqualStrings(ancestor.slice(), hop.target());
                try std.testing.expectEqual(model.turn_id, hop.row.cause_position.get());
                {
                    const deferral = storage.queue().deferOnThisThread();
                    defer deferral.end();
                    try std.testing.expect(try storage.receiveEnding(&hop, null, .{}) == .applied);
                    try expectPeerCommitReleased(&storage);
                }
                try std.testing.expect(try storage.receiveEnding(&hop, null, .{}) == .replayed);
                try std.testing.expect(try storage.acknowledgeDelivery(&hop, .{}));
                try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE kind='ending' AND source_id=?1 AND source_ref=?2 AND position IS NOT NULL", .{ model.turn_id, child.slice() }));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{ancestor.slice()}));
                for ([_]*const @import("../domain/peer.zig").Envelope{ &mail, &hop }) |received| {
                    try store_testing.handDelete(&storage, "DELETE FROM command WHERE command_key=?1", .{received.key.slice()});
                    try std.testing.expect(try storage.receiveEnding(received, null, .{}) == .gone);
                }
                try std.testing.expect(try storage.nextDelivery() == null);
            }
        }
    }.run);
}

const LegacyForward = enum { absent, pending, positioned };

fn endingRows66(comptime forward: LegacyForward, comptime suppress_message: bool) [:0]const u8 {
    const insert = "INSERT INTO session_forward(forward_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at) VALUES(2,'parent','d8mv7p',2,3,";
    const keep_forward = switch (forward) {
        .absent => "",
        .pending => insert ++ "NULL,0,NULL);",
        .positioned => insert ++ "3,0,1793781720);UPDATE session SET next_position=4 WHERE session_ref='parent';",
    };
    return comptime std.fmt.comptimePrint("{s}{s}{s}", .{
        "INSERT INTO session(session_ref,workspace,provider,codec,model,instructions_content_id,tool_set_id,permission_mode,revision,created_at,next_position,created_seq,workspace_digest,workspace_key) " ++
            "SELECT 'parent',workspace,provider,codec,model,instructions_content_id,tool_set_id,permission_mode,revision,created_at,3,4,workspace_digest,workspace_key FROM session WHERE session_ref='rhvzwc';" ++
            "UPDATE session SET parent_ref='parent',next_position=9 WHERE session_ref='d8mv7p';" ++
            "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) " ++
            "SELECT 'upgrade-ask',kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,10 FROM core_command WHERE command_key='fixture-answer-key';" ++
            "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) " ++
            "SELECT 'rui.core/ending/1',kind,'parent',input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,11 FROM core_command WHERE command_key='fixture-answer-key';" ++
            "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,sender_position) VALUES(3,'d8mv7p','upgrade-ask',2,6,NULL,1793781720,NULL,NULL),(4,'parent','rui.core/ending/1',5,2,NULL,1793781720,'d8mv7p',8);" ++
            "INSERT INTO turn(turn_id,session_ref,first_admission_id,input_cutoff,operation_id,outcome_code,outcome_content_id,outcome_position,outcome_at,continuation_operation_id) VALUES(3,'d8mv7p',3,3,3,'completed',5,7,1793781720,NULL);" ++
            "UPDATE message_admission SET turn_id=3 WHERE admission_id=3;" ++
            "INSERT INTO model_operation(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,resolution_content_id,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override) " ++
            "SELECT 3,3,session_ref,settings_revision,3,6,purpose,compaction_trigger,output_reservation,reasoning_effort,output_item_count,attempt_ordinal,auth_refresh_claimed,retry_due_at_ms,last_failure_code,resolution_code,5,response_id,model_evidence,request_id,usage_uncached_tokens,usage_cache_read_tokens,usage_cache_write_tokens,usage_output_tokens,interrupted_by_command_key,attempt_at,retry_scheduled_at,resolved_at,history_floor,history_level,history_dropped,tool_set_id,effort_source_revision,previous_reasoning_effort,effort_update,previous_effort_override FROM model_operation WHERE operation_id=1;" ++
            "INSERT INTO session_forward(forward_id,target_ref,child_ref,kind,source_id,position,ordinal,delivered_at) VALUES(1,'parent','d8mv7p',2,1,NULL,0,NULL);",
        keep_forward,
        std.fmt.comptimePrint("INSERT INTO session_ending_owed(turn_id,delivered,suppress_message) VALUES(1,1,0),(3,0,{d});", .{@intFromBool(suppress_message)}),
    });
}

fn endingStart66(comptime forward: LegacyForward, comptime suppress_message: bool) history.Start {
    @setEvalBranchQuota(200_000);
    return .{ .format = 66, .sql = history.FormatSql.neutral(endingRows66(forward, suppress_message)) };
}

test "ending migration delivers only missing Activity and input once regardless of historical suppression" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            inline for (std.enums.values(LegacyForward)) |forward| {
                inline for (.{ false, true }) |suppress_message| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    const start = comptime endingStart66(forward, suppress_message);
                    var storage: Store = undefined;
                    try history.openAt(case, &storage, &tmp, std.testing.io, &start);
                    var opened = true;
                    defer if (opened) {
                        storage.close() catch unreachable;
                    };
                    const positioned: u64 = @intFromBool(forward == .positioned);
                    try std.testing.expectEqual(positioned, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE target_ref='parent' AND kind='ending'", .{}));
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref='parent'", .{}));
                    var seen_event = false;
                    var seen_input = false;
                    for (0..2) |_| {
                        const mail = (try storage.nextDelivery()).?;
                        try std.testing.expectEqualStrings("parent", mail.target());
                        switch (mail.row.cause_position.get()) {
                            1 => {
                                try std.testing.expect(mail.row.kind == .event);
                                seen_event = true;
                            },
                            3 => {
                                try std.testing.expect(if (forward == .positioned) mail.row.kind == .input else mail.row.kind == .ending);
                                seen_input = true;
                            },
                            else => return error.UnexpectedEnding,
                        }
                        try std.testing.expect(try storage.receiveEnding(&mail, null, .{}) == .applied);
                        try std.testing.expect(try storage.receiveEnding(&mail, null, .{}) == .replayed);
                        try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));
                    }
                    try std.testing.expect(seen_event and seen_input);
                    try storage.close();
                    opened = false;
                    try history.reopen(case, &storage, &tmp, std.testing.io);
                    opened = true;
                    try std.testing.expect(try storage.nextDelivery() == null);
                    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref='parent'", .{}));
                    try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE target_ref='parent' AND kind='ending' AND position IS NOT NULL", .{}));
                    if (forward == .positioned) try std.testing.expectEqual(@as(u64, 3), try store_testing.queryU64(&storage, "SELECT position FROM session_inbox WHERE target_ref='parent' AND kind='ending' AND source_id=3", .{}));
                }
            }
        }
    }.run);
}

test "ending receipt and positioned input completion work stays flat with received endings" {
    try store_testing.forEachEngine(struct {
        const Work = struct { pending_receipt: u64, completion: ?u64, applied_receipt: u64 };

        fn run(case: *store_testing.Case) !void {
            const small = try measure(case, 10);
            const large = try measure(case, 10_000);
            try expectFlat(small.pending_receipt, large.pending_receipt);
            try expectFlat(small.applied_receipt, large.applied_receipt);
            if (!case.rerun) try expectFlat(small.completion.?, large.completion.?);
        }

        fn expectFlat(small: u64, large: u64) !void {
            try std.testing.expect(small > 0 and large > 0);
            try std.testing.expect(large <= small + small / 10);
        }

        fn measure(case: *store_testing.Case, received: u64) !Work {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const start = comptime endingStart66(.positioned, false);
            var storage: Store = undefined;
            try history.openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            const event = (try storage.nextDelivery()).?;
            try std.testing.expect(event.row.kind == .event);
            try std.testing.expect(try storage.receiveEnding(&event, null, .{}) == .applied);
            try std.testing.expect(try storage.acknowledgeDelivery(&event, .{}));
            const input = (try storage.nextDelivery()).?;
            try std.testing.expect(input.row.kind == .input);

            try store_testing.exec(&storage, "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,source_id,position,message_delivered,applied_at,outcome) " ++
                "WITH RECURSIVE sequence(value) AS (SELECT 0 UNION ALL SELECT value+1 FROM sequence WHERE value<99), " ++
                "numbers(n) AS (SELECT 100*a.value+b.value FROM sequence a CROSS JOIN sequence b) " ++
                "SELECT 100+n,'parent','d8mv7p','ending',100+n,5+n,1,1793781720,'applied' FROM numbers WHERE n<?1", .{received - 1});
            try store_testing.exec(&storage, "UPDATE session_state SET next_position=next_position+?1 WHERE session_ref='parent'", .{received - 1});
            try std.testing.expectEqual(received, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_inbox WHERE target_ref='parent' AND kind='ending' AND message_delivered=1", .{}));

            var counter: store_testing.ReadWork = .{};
            errdefer counter.cancel();
            try counter.begin(case, &storage);
            const pending = try storage.readReceipt(&input);
            const pending_work = try counter.finish();
            try std.testing.expect(pending == null);

            const completion_work = work: {
                const oracle = storage.testing_head_oracle;
                storage.testing_head_oracle = false;
                defer storage.testing_head_oracle = oracle;
                // MySQL: the session's Handler_read counters start over on reconnect.
                if (!case.rerun) try counter.begin(case, &storage);
                const result = try storage.receiveEnding(&input, null, .{});
                const reads = if (case.rerun) null else try counter.finish();
                try std.testing.expectEqual(.applied, result);
                break :work reads;
            };
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT message_delivered FROM session_inbox WHERE target_ref='parent' AND kind='ending' AND source_id=3 AND position=3", .{}));

            try counter.begin(case, &storage);
            const applied = try storage.readReceipt(&input);
            const applied_work = try counter.finish();
            try std.testing.expect(applied != null and applied.?.reply.accepted);
            std.debug.print("{d} received endings ({s}): pending receipt={d} positioned input completion with obligations={?d} applied receipt={d}\n", .{
                received,
                switch (case.engine) {
                    .sqlite => "SQLite VM steps",
                    .mysql => "MySQL handler reads",
                },
                pending_work,
                completion_work,
                applied_work,
            });
            return .{ .pending_receipt = pending_work, .completion = completion_work, .applied_receipt = applied_work };
        }
    }.run);
}

fn outcomeBackfill94() history.Start {
    @setEvalBranchQuota(100_000);
    return .{ .format = 94, .sql = history.FormatSql.neutral(
        "UPDATE action_operation SET resolution_code='succeeded',resolution_content_id=2,acceptance_position=20,resolved_at=1793781720 WHERE action_id=1;" ++
            "UPDATE action_operation SET resolution_code='succeeded',resolution_content_id=2,acceptance_position=21,resolved_at=1793781720 WHERE action_id=2;" ++
            "UPDATE session SET next_position=22 WHERE session_ref='brhkcj';" ++
            "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) " ++
            "SELECT 'rui.core/message_agent/1',kind,'k7m2qx',input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,20 FROM core_command WHERE command_key='fixture-answer-key';" ++
            "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) " ++
            "SELECT 'rui.core/start_agent/2',kind,'p4t9vw',input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,21 FROM core_command WHERE command_key='fixture-answer-key';",
    ) };
}

test "the step to format 95 gives a call that already sent or started the line it would have shown" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const start = comptime outcomeBackfill94();
            try history.openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            try expectOutcomeLine(&storage, 1, "Messaged ", "k7m2qx");
            try expectOutcomeLine(&storage, 2, "Started ", "p4t9vw");
        }
    }.run);
}

fn senderRecord95() history.Start {
    @setEvalBranchQuota(100_000);
    return .{ .format = 95, .sql = history.FormatSql.neutral(
        "INSERT INTO core_command(command_key,kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,command_seq) " ++
            "SELECT 'sent-peer',kind,target,input_digest,primary_content_id,secondary_content_id,accepted,code,revision,created,30 FROM core_command WHERE command_key='fixture-answer-key';" ++
            "INSERT INTO message_admission(admission_id,session_ref,command_key,content_id,admission_position,turn_id,admitted_at,sender_session_ref,sender_position,source_kind) " ++
            "VALUES(3,'d8mv7p','sent-peer',2,6,NULL,1793781720,'brhkcj',9,2);" ++
            "INSERT INTO core_command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq) " ++
            "VALUES('sent-refused',2,'absent',X'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',0,'unknown_session',0,0,31);" ++
            "INSERT INTO sent_rejection(command_key,sender_session_ref,sender_position,rejected_at) VALUES('sent-refused','brhkcj',10,1793781720);" ++
            "UPDATE session SET next_position=11 WHERE session_ref='brhkcj'",
    ) };
}

test "the step to format 97 drops the sender-side record and keeps the sender of each peer Message" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const start = comptime senderRecord95();
            try history.openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission m WHERE m.command_key='sent-peer' AND m.session_ref='d8mv7p' AND m.sender_session_ref='brhkcj' AND m.source_kind=2 AND m.admission_position=6", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key='sent-refused' AND accepted=0 AND code='unknown_session'", .{}));
            try std.testing.expectEqual(@as(u64, 11), try store_testing.queryU64(&storage, "SELECT next_position FROM session_state WHERE session_ref='brhkcj'", .{}));
        }
    }.run);
}

test "configure parent inherits binding without a task, uses the create round budget and delivers child endings" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var parent_spec = try completeConfiguration("parent-create-owner", "", workspace, "model-a");
            parent_spec.configuration.tools = try .of(&.{ "bash", "start_agent" });
            const parent = (try storage.configure(&parent_spec, .{})).accepted.session;
            var child: wire_request.ConfigureCommand = .{};
            try child.key.set("parent-create-child");
            child.configuration = try testingAgentSpec(&.{"bash"}, "ask");
            child.configuration.parent.state = .value;
            try child.configuration.parent.value.set(parent.slice());
            var meter: RoundMeter = .{ .storage = &storage };
            if (!case.rerun) meter.start();
            const reconnects_before = if (case.rerun) store_testing.engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects else 0;
            const result = try storage.configure(&child, .{});
            try std.testing.expect(result == .accepted);
            if (!case.rerun) {
                try meter.stop(.configure);
                const measured = meter.measured.get(.configure).?;
                try std.testing.expectEqual(round_budgets.get(.configure), measured.rounds);
                if (case.engine == .mysql) try std.testing.expectEqual(measured.shape.expected(), measured.shape.queries);
            } else {
                try std.testing.expect(store_testing.engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects > reconnects_before);
            }
            const session = result.accepted.session;
            const configured = try storage.inspectSessionForTesting(session.slice());
            try expectToolSetNames(&storage, configured.tool_set_id, &.{"bash"});
            try std.testing.expectEqualStrings("ask", configured.permission_mode.slice());
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND parent_ref=?2 AND workspace=?3 AND provider='codex'", .{ session.slice(), parent.slice(), workspace }));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{session.slice()}));
            const report = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 128 * 1024, .current);
            defer std.testing.allocator.free(report);
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, report, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings(parent.slice(), parsed.value.object.get("session").?.object.get("parent").?.string);
            const replay = try storage.configure(&child, .{});
            try std.testing.expect(replay == .accepted and replay.accepted.replayed);
            try std.testing.expectEqualStrings(session.slice(), replay.accepted.session.slice());
            try child.configuration.parent.value.set("zzzzzz");
            try std.testing.expect(try storage.configure(&child, .{}) == .conflict);
            try submitTestMessage(&storage, &tmp, "native-child-task", "native-child-task", session.slice(), "answer");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            {
                var view: TestingPage = undefined;
                view.open(&storage, model);
                defer view.close();
                var settings: HistoricalSettings = undefined;
                try view.settings(&settings);
                try std.testing.expect(settings.parent != null);
                try std.testing.expectEqualStrings(parent.slice(), settings.parent.?.slice());
            }
            const item = "{\"type\":\"message\",\"id\":\"native-child-answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"hello\"}]}";
            try settleItemsForTesting(&storage, &tmp, model, &.{item}, "hello");
            try std.testing.expect(try store_testing.deliverChildEnding(&storage, model.turn_id, .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND sender_session_ref=?2", .{ parent.slice(), session.slice() }));
        }
    }.run);
}

test "configure parent refuses every widening field, missing or ended parents and parent on update" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("parent-refuse-owner", "", workspace, "model-a");
            create.configuration.tools = try .of(&.{"start_agent"});
            try create.configuration.permission_mode.value.set("ask");
            const parent = (try storage.configure(&create, .{})).accepted.session;
            const Case = enum { tools, permission, provider, workspace, missing, update, ended };
            for (std.enums.values(Case), 0..) |variant, index| {
                var child: wire_request.ConfigureCommand = .{};
                var key_buffer: [64]u8 = undefined;
                try child.key.set(try std.fmt.bufPrint(&key_buffer, "parent-refuse-{d}", .{index}));
                child.configuration = try testingAgentSpec(&.{}, "ask");
                child.configuration.parent.state = .value;
                try child.configuration.parent.value.set(parent.slice());
                const expected: protocol.ConfigurationRejection = switch (variant) {
                    .tools => refusal: {
                        child.configuration.tools = try .of(&.{"bash"});
                        break :refusal .tools_not_in_parent;
                    },
                    .permission => refusal: {
                        try child.configuration.permission_mode.value.set("bypass");
                        break :refusal .permission_mode_wider_than_parent;
                    },
                    .provider => refusal: {
                        child.configuration.provider.state = .value;
                        try child.configuration.provider.value.set("codex");
                        break :refusal .parent_provider_forbidden;
                    },
                    .workspace => refusal: {
                        child.configuration.workspace.state = .value;
                        try child.configuration.workspace.value.set(workspace);
                        break :refusal .parent_workspace_forbidden;
                    },
                    .missing => refusal: {
                        try child.configuration.parent.value.set("zzzzzz");
                        break :refusal .unknown_session;
                    },
                    .update => refusal: {
                        child.session = parent;
                        break :refusal .parent_on_update;
                    },
                    .ended => refusal: {
                        var archive: protocol.SessionArchiveCommand = .{ .archived = true };
                        try archive.key.set("parent-ended");
                        try archive.session.set(parent.slice());
                        try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
                        break :refusal .unknown_session;
                    },
                };
                const result = try storage.configure(&child, .{});
                try std.testing.expect(result == .rejected);
                try std.testing.expectEqual(expected, result.rejected.code);
                const replay = try storage.configure(&child, .{});
                try std.testing.expect(replay == .rejected and replay.rejected.replayed);
                try std.testing.expectEqual(expected, replay.rejected.code);
                if (variant == .tools or variant == .permission or variant == .provider or variant == .workspace) {
                    const outcome = try storage.commandResult(child.key.slice());
                    try std.testing.expect(outcome.length > 0);
                }
            }
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE parent_ref=?1", .{parent.slice()}));
        }
    }.run);
}

test "received Activity rejects disagreement with their accepted Message source" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Damage = enum { kind, accepted, target, content, missing_content, missing_command };
            {
                inline for (std.enums.values(Damage)) |damage| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    var path: [protocol.max_workspace_bytes]u8 = undefined;
                    var create = try completeConfiguration("source-check-sender", "", try canonicalCwd(std.testing.io, &path), "model-a");
                    create.configuration.tools = try .of(&.{"message_agent"});
                    create.configuration.permission_mode.state = .value;
                    try create.configuration.permission_mode.value.set("bypass");
                    const sender = (try storage.configure(&create, .{})).accepted.session;
                    const receiver = try configureTestSession(&storage, "source-check-receiver");
                    try submitTestMessage(&storage, &tmp, "source-check-task", "source-check-task", sender.slice(), "send");
                    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    const original = "\xef\xbb\xbfexact\x00peer";
                    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                    defer arena.deinit();
                    const call = try shared_fixtures.messageCall(arena.allocator(), "send", .{ .id = receiver.slice(), .text = original });
                    try settleCallsForTesting(&storage, &tmp, model, "source-check-call", &.{call});
                    const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                    try std.testing.expect(try store_testing.sendMessage(&storage, action.binding, receiver.slice(), null));
                    const request: protocol.ActivityPage = .{ .session = receiver, .kinds = .initOne(.received) };
                    const page = try store_core.activityPageForTesting(&storage, request);
                    try std.testing.expectEqual(@as(usize, 1), page.count);
                    const id = try store_testing.queryU64(&storage, "SELECT content_id FROM admission WHERE session_ref=?1", .{receiver.slice()});
                    try expectContent(&storage, try testingContentReference(&storage, id), original);
                    try std.testing.expect(!storage.isFenced());
                    switch (damage) {
                        .kind => try store_testing.exec(&storage, "UPDATE command SET kind=1 WHERE command_key=(SELECT command_key FROM admission WHERE session_ref=?1)", .{receiver.slice()}),
                        .accepted => try store_testing.exec(&storage, "UPDATE command SET accepted=0 WHERE command_key=(SELECT command_key FROM admission WHERE session_ref=?1)", .{receiver.slice()}),
                        .target => try store_testing.exec(&storage, "UPDATE command SET target=?1 WHERE command_key=(SELECT command_key FROM admission WHERE session_ref=?2)", .{ sender.slice(), receiver.slice() }),
                        .content => try store_testing.exec(&storage, "UPDATE command SET primary_content_id=(SELECT m.content_id FROM admission m WHERE m.command_key='source-check-task') WHERE command_key=(SELECT command_key FROM admission WHERE session_ref=?1)", .{receiver.slice()}),
                        .missing_content => try store_testing.exec(&storage, "UPDATE command SET primary_content_id=NULL WHERE command_key=(SELECT command_key FROM admission WHERE session_ref=?1)", .{receiver.slice()}),
                        .missing_command => try store_testing.withoutForeignKeys(&storage, "DELETE FROM command WHERE command_key=(SELECT command_key FROM admission WHERE session_ref=?1)", .{receiver.slice()}),
                    }
                    try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, request));
                    try std.testing.expect(!storage.isFenced());
                }
            }
        }
    }.run);
}

test "parent authority refuses explicit widening across Configure Message and start_agent and preserves refused replay" {
    try store_testing.forEachEngine(struct {
        const Surface = enum { configure, message, start_agent };

        fn widen(storage: *Store, parent: protocol.Bounded(protocol.max_session_bytes)) !void {
            var patch: wire_request.ConfigureCommand = .{ .session = parent };
            try patch.key.set("default-parent-widen");
            patch.configuration.tools.state = .value;
            for (tool_defs.built_in_tool_set.records) |record| try patch.configuration.tools.insert(record.name);
            patch.configuration.loaded_tools = patch.configuration.tools;
            patch.configuration.permission_mode.state = .value;
            try patch.configuration.permission_mode.value.set("bypass");
            try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
        }

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Surface)) |surface| for ([_]bool{ false, true }) |permission_only| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                var create = try completeConfiguration("default-parent", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
                create.configuration.tools = try .of(&.{"start_agent"});
                try create.configuration.permission_mode.value.set("ask");
                const parent = (try storage.configure(&create, .{})).accepted.session;
                const expected: protocol.ConfigurationRejection = if (permission_only) .permission_mode_wider_than_parent else .tools_not_in_parent;
                var child: wire_request.ConfigureCommand = .{};
                try child.key.set("default-child");
                child.configuration.model.state = .value;
                try child.configuration.model.value.set("model-a");
                if (permission_only) {
                    child.configuration.tools = try .of(&.{});
                    child.configuration.permission_mode.state = .value;
                    try child.configuration.permission_mode.value.set("bypass");
                } else {
                    child.configuration.tools = try .of(&.{"bash"});
                }
                if (surface == .start_agent) {
                    try submitTestMessage(&storage, &tmp, "default-parent-message", "default-parent-message", parent.slice(), "start agents");
                    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try settleCallsForTesting(&storage, &tmp, model, "default-parent-calls", &.{
                        .{ .item_id = "default-item-one", .name = "start_agent", .encoded_call_id = "default-call-one", .decoded_call_id = "default-call-one", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                        .{ .item_id = "default-item-two", .name = "start_agent", .encoded_call_id = "default-call-two", .decoded_call_id = "default-call-two", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                    });
                    const first = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                    try std.testing.expect(try storage.startAgent(first.binding, parent.slice(), "read", true, &child.configuration, null, .{}) == .failed);
                    const reason = if (permission_only)
                        "spec.permissionMode: you ask before running commands, so your agents ask too. Nothing was started."
                    else
                        "spec.tools: bash is not one of your tools. Nothing was started.";
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='failed' AND c.digest=?2", .{ first.binding.action_id, store_testing.Blob{ .bytes = &protocol.contentDigest(reason) } }));
                    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE parent_ref=?1", .{parent.slice()}));
                    try widen(&storage, parent);
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='failed' AND c.digest=?2", .{ first.binding.action_id, store_testing.Blob{ .bytes = &protocol.contentDigest(reason) } }));
                    const second = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                    try std.testing.expect(try storage.startAgent(second.binding, parent.slice(), "read", true, &child.configuration, null, .{}) == .started);
                } else {
                    child.configuration.parent.state = .value;
                    try child.configuration.parent.value.set(parent.slice());
                    if (surface == .configure) {
                        const refused = try storage.configure(&child, .{});
                        try std.testing.expect(refused == .rejected);
                        try std.testing.expectEqual(expected, refused.rejected.code);
                        try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE parent_ref=?1", .{parent.slice()}));
                        try widen(&storage, parent);
                        const replay = try storage.configure(&child, .{});
                        try std.testing.expect(replay == .rejected and replay.rejected.replayed);
                        try std.testing.expectEqual(expected, replay.rejected.code);
                        try child.key.set("default-child-fresh");
                        try std.testing.expect(try storage.configure(&child, .{}) == .accepted);
                    } else {
                        const text = "child task";
                        const file = try tmp.dir.createFile(std.testing.io, "default-child-message", .{ .read = true });
                        try file.writeStreamingAll(std.testing.io, text);
                        try file.sync(std.testing.io);
                        var message = try completeMessage("default-child", "", file, text);
                        defer message.removeTemporaryContent(std.testing.io) catch unreachable;
                        message.configuration = child.configuration;
                        const refused = storage.submitMessageWithModel(&message, null, .{});
                        try std.testing.expect(refused == .rejected);
                        try std.testing.expectEqualStrings(@tagName(expected), @tagName(refused.rejected.code));
                        try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE parent_ref=?1", .{parent.slice()}));
                        try widen(&storage, parent);
                        const replay = storage.submitMessageWithModel(&message, null, .{});
                        try std.testing.expect(replay == .rejected and replay.rejected.replayed);
                        try std.testing.expectEqualStrings(@tagName(expected), @tagName(replay.rejected.code));
                        try message.key.set("default-child-fresh");
                        try std.testing.expect(storage.submitMessageWithModel(&message, null, .{}) == .accepted);
                    }
                }
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE parent_ref=?1", .{parent.slice()}));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE parent_ref=?1 AND model=?2", .{ parent.slice(), "model-a" }));
            };
        }
    }.run);
}

test "child creation inherits restricted parent tools and permission" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("inherit-parent", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            create.configuration.tools = try .of(&.{ "bash", "find_tools", "start_agent" });
            create.configuration.loaded_tools = try .of(&.{ "find_tools", "start_agent" });
            try create.configuration.permission_mode.value.set("ask");
            const parent = (try storage.configure(&create, .{})).accepted.session;
            var child: wire_request.ConfigureCommand = .{};
            try child.key.set("inherit-child");
            child.configuration.parent.state = .value;
            try child.configuration.parent.value.set(parent.slice());
            child.configuration.model.state = .value;
            try child.configuration.model.value.set("model-a");
            const result = try storage.configure(&child, .{});
            try std.testing.expect(result == .accepted);
            const reference = result.accepted.session;
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session child JOIN session parent ON parent.session_ref=child.parent_ref WHERE child.session_ref=?1 AND child.tool_set_id=parent.tool_set_id AND child.loaded_tool_set_id=parent.loaded_tool_set_id AND child.permission_mode=parent.permission_mode", .{reference.slice()}));
        }
    }.run);
}

test "start_agent validates its model before parent tool authority" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var parent_spec = try completeConfiguration("agent-model-order-parent", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            parent_spec.configuration.tools = try .of(&.{"start_agent"});
            const parent = (try storage.configure(&parent_spec, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "agent-model-order-message", "agent-model-order-message", parent.slice(), "start children");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, model, "agent-model-order-calls", &.{
                .{ .item_id = "missing", .name = "start_agent", .encoded_call_id = "missing", .decoded_call_id = "missing", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                .{ .item_id = "null", .name = "start_agent", .encoded_call_id = "null", .decoded_call_id = "null", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                .{ .item_id = "empty", .name = "start_agent", .encoded_call_id = "empty", .decoded_call_id = "empty", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            });
            for (0..3) |index| {
                const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                var child: wire_request.ConfigureCommand = .{};
                child.configuration.model.state = switch (index) {
                    0 => .omitted,
                    1 => .explicit_null,
                    else => .value,
                };
                const reason = if (index == 0)
                    "Rui could not start the agent: its spec is missing [\"model\"] (missing_settings). Nothing was started."
                else
                    "Rui could not start the agent (invalid_model). Nothing was started.";
                try std.testing.expect(try storage.startAgent(action.binding, parent.slice(), "read", true, &child.configuration, null, .{}) == .failed);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='failed' AND c.digest=?2", .{ action.binding.action_id, store_testing.Blob{ .bytes = &protocol.contentDigest(reason) } }));
            }
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE parent_ref=?1", .{parent.slice()}));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

fn expectAppLane(storage: *Store, session: []const u8, lane: []const u8) !void {
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND app_lane=?2", .{ session, lane }));
}

fn childCreation(key: []const u8, parent: []const u8) !wire_request.ConfigureCommand {
    var command: wire_request.ConfigureCommand = .{};
    try command.key.set(key);
    command.configuration = try shared_fixtures.testingAgentSpec(&.{}, "bypass");
    command.configuration.parent.state = .value;
    try command.configuration.parent.value.set(parent);
    command.configuration.model.state = .value;
    try command.configuration.model.value.set("model-a");
    return command;
}

test "SES-22 a child's app lane is its creator's lane when attached or detached, and configure and replay keep it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var create = try completeConfiguration("lane-root", "", workspace, "model-a");
            create.configuration.tools = try .of(&.{"start_agent"});
            const root = (try storage.configure(&create, .{})).accepted.session;
            try expectAppLane(&storage, root.slice(), root.slice());

            var attached_command = try childCreation("lane-attached", root.slice());
            const attached = (try storage.configure(&attached_command, .{})).accepted.session;
            try expectAppLane(&storage, attached.slice(), root.slice());

            var grandchild_command = try childCreation("lane-grandchild", attached.slice());
            const grandchild = (try storage.configure(&grandchild_command, .{})).accepted.session;
            try expectAppLane(&storage, grandchild.slice(), root.slice());

            var label_command: wire_request.ConfigureCommand = .{};
            try label_command.key.set("lane-attached-label");
            try label_command.session.set(attached.slice());
            label_command.configuration.label.state = .value;
            try label_command.configuration.label.value.set("renamed");
            try std.testing.expect((try storage.configure(&label_command, .{})) == .accepted);
            try expectAppLane(&storage, attached.slice(), root.slice());

            const replay = try storage.configure(&attached_command, .{});
            try std.testing.expect(replay.accepted.replayed);
            try std.testing.expectEqualStrings(attached.slice(), replay.accepted.session.slice());
            try expectAppLane(&storage, attached.slice(), root.slice());

            try submitTestMessage(&storage, &tmp, "lane-detached-message", "lane-detached-key", root.slice(), "start a child");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const arguments = "{\"task\":\"read\",\"attached\":false,\"spec\":{\"model\":\"model-a\",\"effort\":null,\"compactAt\":100000,\"tools\":[],\"permissionMode\":\"ask\"}}";
            const encoded = try std.json.Stringify.valueAlloc(arena.allocator(), arguments, .{});
            var calls = [_]TestingCall{.{ .item_id = "lane-detached-item", .name = "start_agent", .encoded_call_id = "lane-detached-call", .decoded_call_id = "lane-detached-call", .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = arguments }};
            try settleCallsForTesting(&storage, &tmp, model, "lane-detached-calls", &calls);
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
            try std.testing.expect(try storage.startAgent(action.binding, root.slice(), start.task, start.attached, &start.configuration, .{ .context = &capture, .call = Capture.call }, .{}) == .started);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND creator_ref=?2 AND parent_ref IS NULL AND app_lane=?2", .{ capture.child.slice(), root.slice() }));
        }
    }.run);
}

fn reportedLine(out: []u8, presentation: std.json.ObjectMap) ![]const u8 {
    const line = presentation.get("line").?.object;
    var writer = std.Io.Writer.fixed(out);
    try writer.writeAll(line.get("before").?.string);
    if (line.get("peer")) |peer| {
        const label = peer.object.get("label");
        try writer.writeAll(if (label != null and label.? == .string) label.?.string else peer.object.get("session").?.string);
    }
    if (line.get("after")) |after| if (after == .string) try writer.writeAll(after.string);
    return writer.buffered();
}

fn expectSubjectLines(storage: *Store, tmp: *std.testing.TmpDir, sender: []const u8, expected: [4][]const u8, recovered: []const u8) !void {
    var request: protocol.ActivityPage = .{ .kinds = .initMany(&.{.call}) };
    try request.session.set(sender);
    const page = try store_core.activityPageForTesting(storage, request);
    try std.testing.expectEqual(@as(usize, 4), page.count);
    for (page.items[0..page.count]) |item| try std.testing.expectEqualStrings(expected[item.value.call.call_ordinal], item.value.call.description.?.slice());
    request.kinds = .full;
    const full = try store_core.activityPageForTesting(storage, request);
    for (full.aggregates.?.call_activity.entries[0..full.aggregates.?.call_activity.count]) |entry| {
        try std.testing.expectEqualStrings(expected[entry.ordinal], entry.presentation.line.?.description().?.slice());
    }
    const bytes = try testingSessionReportWithProfile(storage, tmp, sender, 256 * 1024, .current);
    defer std.testing.allocator.free(bytes);
    var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer report.deinit();
    const unresolved = report.value.object.get("actions").?.object.get("unresolved").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), unresolved.len);
    for (unresolved) |row| {
        var text: [256]u8 = undefined;
        const ordinal = try std.fmt.parseInt(usize, row.object.get("call_ordinal").?.string, 10);
        try std.testing.expectEqualStrings(expected[ordinal], try reportedLine(&text, row.object.get("presentation").?.object));
    }
    const recovery = (try store_testing.observeCommandForTesting(storage, "line-recovery-message")).kind.message.?.recovery;
    try std.testing.expectEqualStrings(recovered, recovery.calls[0].description.?.slice());
}

const SubjectFixture = struct {
    sender: protocol.Bounded(protocol.max_session_bytes),
    peer: protocol.Bounded(protocol.max_session_bytes),
    model: store_core.AttemptBinding,
    recovery_model: store_core.AttemptBinding,
    message_name: u64,
    transcript_name: u64,

    fn open(case: *store_testing.Case, tmp: *std.testing.TmpDir, storage: *Store) !SubjectFixture {
        try store_testing.testingStore(case, storage, tmp, std.testing.io);
        var path: [protocol.max_workspace_bytes]u8 = undefined;
        var create = try completeConfiguration("line-sender", "", try canonicalCwd(std.testing.io, &path), "model-a");
        create.configuration.tools = try .of(&.{ "message_agent", "read_transcript" });
        create.configuration.permission_mode.state = .value;
        try create.configuration.permission_mode.value.set("bypass");
        const sender = (try storage.configure(&create, .{})).accepted.session;
        const peer = try configureTestSession(storage, "line-peer");
        try store_testing.exec(storage, "UPDATE session SET label='Review the WAL' WHERE session_ref=?1", .{peer.slice()});
        try submitTestMessage(storage, tmp, "line-sender-input", "line-sender-message", sender.slice(), "go");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const names = [_][]const u8{ "message_agent", "message_agent", "read_transcript", "read_transcript" };
        const ids = [_][]const u8{ peer.slice(), "zzzzzz", peer.slice(), "zzzzzz" };
        var calls: [4]TestingCall = undefined;
        var arguments: [4][96]u8 = undefined;
        var encoded: [4][128]u8 = undefined;
        var item_ids: [4][8]u8 = undefined;
        for (&calls, names, ids, 0..) |*call, name, id, at| {
            const decoded = if (std.mem.eql(u8, name, "message_agent"))
                try std.fmt.bufPrint(&arguments[at], "{{\"id\":\"{s}\",\"text\":\"hello\"}}", .{id})
            else
                try std.fmt.bufPrint(&arguments[at], "{{\"id\":\"{s}\"}}", .{id});
            var writer = std.Io.Writer.fixed(&encoded[at]);
            try std.json.Stringify.value(decoded, .{}, &writer);
            const quoted = writer.buffered();
            const item = try std.fmt.bufPrint(&item_ids[at], "item-{d}", .{at});
            call.* = .{ .item_id = item, .name = name, .encoded_call_id = item, .decoded_call_id = item, .encoded_arguments = quoted[1 .. quoted.len - 1], .decoded_arguments = decoded };
        }
        try settleCallsForTesting(storage, tmp, model, "line-calls", &calls);
        const recovering = try configureTestSessionWithMode(storage, "line-recovering", "bypass");
        try submitTestMessage(storage, tmp, "line-recovery-input", "line-recovery-message", recovering.slice(), "run");
        const recovery_model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        _ = try shared_fixtures.recoverPairForTesting(storage, tmp, recovery_model, "line-recovery-calls");
        return .{
            .sender = sender,
            .peer = peer,
            .model = model,
            .recovery_model = recovery_model,
            .message_name = try store_testing.queryU64(storage, "SELECT name_content_id FROM model_output_item WHERE operation_id=?1 AND call_ordinal=0", .{model.operation_id}),
            .transcript_name = try store_testing.queryU64(storage, "SELECT name_content_id FROM model_output_item WHERE operation_id=?1 AND call_ordinal=2", .{model.operation_id}),
        };
    }

    fn recovered(self: *const SubjectFixture, storage: *Store, name: u64, subject: ?[]const u8) !void {
        if (subject) |named| return store_testing.exec(storage, "UPDATE model_output_item SET name_content_id=?1,call_label=NULL,call_subject=?2 WHERE operation_id=?3 AND call_ordinal=1", .{ name, named, self.recovery_model.operation_id });
        try store_testing.exec(storage, "UPDATE model_output_item SET name_content_id=?1,call_label=NULL,call_subject=NULL WHERE operation_id=?2 AND call_ordinal=1", .{ name, self.recovery_model.operation_id });
    }
};

test "TPR-4 every reader derives a Session-naming call's line from its saved subject, and a renamed peer changes it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const fixture = try SubjectFixture.open(case, &tmp, &storage);
            defer storage.close() catch unreachable;
            const sender = fixture.sender.slice();
            const known = [4][]const u8{ "Message Review the WAL", "Message zzzzzz", "Read Review the WAL's transcript", "Read zzzzzz's transcript" };
            try fixture.recovered(&storage, fixture.message_name, fixture.peer.slice());
            try expectSubjectLines(&storage, &tmp, sender, known, "Message Review the WAL");
            try fixture.recovered(&storage, fixture.transcript_name, "zzzzzz");
            try expectSubjectLines(&storage, &tmp, sender, known, "Read zzzzzz's transcript");
            try store_testing.exec(&storage, "UPDATE session SET label='Fix the cache' WHERE session_ref=?1", .{fixture.peer.slice()});
            try fixture.recovered(&storage, fixture.transcript_name, fixture.peer.slice());
            try expectSubjectLines(&storage, &tmp, sender, .{ "Message Fix the cache", "Message zzzzzz", "Read Fix the cache's transcript", "Read zzzzzz's transcript" }, "Read Fix the cache's transcript");
            try fixture.recovered(&storage, fixture.transcript_name, null);
            try std.testing.expectEqualStrings("Read own transcript", (try store_testing.observeCommandForTesting(&storage, "line-recovery-message")).kind.message.?.recovery.calls[0].description.?.slice());
        }
    }.run);
}

const CallDamage = enum { subject, name };
const CallReader = enum { activity, report, recovery };

fn Damaged(comptime damage: CallDamage, comptime reader: CallReader) type {
    return struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            const fixture = try SubjectFixture.open(case, &tmp, &storage);
            defer storage.close() catch unreachable;
            const long_session = try configureTestSession(&storage, "line-long");
            try submitTestMessage(&storage, &tmp, "line-long-input", "line-long-message", long_session.slice(), &@as([100]u8, @splat('x')));
            const long_name = try store_testing.queryU64(&storage, "SELECT m.content_id FROM admission m WHERE m.command_key='line-long-message'", .{});
            const operation = if (reader == .recovery) fixture.recovery_model.operation_id else fixture.model.operation_id;
            const call: u64 = if (reader == .recovery) 1 else 0;
            switch (damage) {
                .subject => try store_testing.exec(&storage, "UPDATE model_output_item SET name_content_id=?1,call_label=NULL,call_subject=?2 WHERE operation_id=?3 AND call_ordinal=?4", .{ fixture.message_name, "b\nd!!!", operation, call }),
                .name => try store_testing.exec(&storage, "UPDATE model_output_item SET name_content_id=?1 WHERE operation_id=?2 AND call_ordinal=?3", .{ long_name, operation, call }),
            }
            switch (reader) {
                .activity => {
                    var request: protocol.ActivityPage = .{ .kinds = .initMany(&.{.call}) };
                    try request.session.set(fixture.sender.slice());
                    try std.testing.expectError(error.SessionDamaged, store_core.activityPageForTesting(&storage, request));
                },
                .report => try std.testing.expectError(error.SessionDamaged, testingSessionReportWithProfile(&storage, &tmp, fixture.sender.slice(), 256 * 1024, .current)),
                .recovery => try std.testing.expectError(error.SessionDamaged, store_testing.observeCommandForTesting(&storage, "line-recovery-message")),
            }
            try std.testing.expect(!storage.isFenced());
        }
    };
}

test "TPR-4 every reader refuses a call whose subject is no Session ID or whose tool name is too long, as a damaged Session that does not fence" {
    inline for (comptime std.meta.tags(CallDamage)) |damage| inline for (comptime std.meta.tags(CallReader)) |reader| try store_testing.forEachEngine(Damaged(damage, reader).run);
}

fn stopRelay163() history.Start {
    @setEvalBranchQuota(100_000);
    return .{ .format = 163, .sql = history.FormatSql.neutral(
        "UPDATE session SET parent_ref='d8mv7p' WHERE session_ref='rhvzwc';" ++
            "UPDATE session SET parent_ref='rhvzwc' WHERE session_ref='brhkcj';" ++
            "INSERT INTO session_inbox(inbox_id,target_ref,source_ref,kind,cause_position,applied_at,outcome) VALUES" ++
            "(901001,'brhkcj','d8mv7p','stop',501,1,'applied')," ++
            "(901002,'rhvzwc','d8mv7p','stop',501,0,NULL)," ++
            "(901003,'brhkcj','d8mv7p','stop',502,0,NULL);",
    ) };
}

test "schema 164 stop delivery replays a seeded receipt on relay and applies the next cause" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const start = comptime stopRelay163();
            var storage: Store = undefined;
            try history.openAt(case, &storage, &tmp, std.testing.io, &start);
            defer storage.close() catch unreachable;
            const first = (try storage.nextDelivery()).?;
            try std.testing.expectEqualStrings("rhvzwc", first.target());
            try std.testing.expect(storage.receiveStop(&first, .{}) == .applied);
            try std.testing.expect(try storage.acknowledgeDelivery(&first, .{}));
            const pending = (try storage.nextDelivery()).?;
            try std.testing.expectEqualStrings("d8mv7p", pending.row.sender_ref.slice());
            try std.testing.expectEqualStrings("brhkcj", pending.target());
            try std.testing.expectEqual(@as(u64, 502), pending.row.cause_position.get());
            try std.testing.expect(storage.receiveStop(&pending, .{}) == .applied);
            try std.testing.expect(try storage.acknowledgeDelivery(&pending, .{}));
            const relay = (try storage.nextDelivery()).?;
            try std.testing.expectEqualStrings("rhvzwc", relay.row.sender_ref.slice());
            try std.testing.expectEqualStrings("brhkcj", relay.target());
            try std.testing.expectEqual(@as(u64, 501), relay.row.cause_position.get());
            try std.testing.expect(storage.receiveStop(&relay, .{}) == .replayed);
            try store_testing.handDelete(&storage, "DELETE FROM command WHERE command_key=?1", .{relay.key.slice()});
            try std.testing.expectEqual(.gone, storage.receiveStop(&relay, .{}));
            try std.testing.expect(try storage.acknowledgeDelivery(&relay, .{}));
            const confirmation = (try storage.nextDelivery()).?;
            try std.testing.expect(confirmation.row.kind == .ending and !confirmation.ending.?.wakes);
            try store_testing.drainPeerMail(&storage);
            try std.testing.expect(try storage.nextDelivery() == null);
        }
    }.run);
}

test "stop delivery resumes at every commit boundary and replay cannot cut off fresh input" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try configureTestSession(&storage, "send");
            const child = try configureTestSession(&storage, "receive");
            const leaf = try configureTestSession(&storage, "leaf");
            try store_testing.attach(&storage, parent.slice(), child.slice());
            try store_testing.attach(&storage, child.slice(), leaf.slice());
            var stop = try completeSessionStop("lost-send", parent.slice());
            try std.testing.expect(try storage.nextDelivery() == null);
            try std.testing.expect(storage.stopSession(&stop, .{ .before_commit = true }) == .infrastructure_failure);
            try std.testing.expect(storage.isFenced());
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox", .{}));
            if (case.engine == .mysql and !case.rerun) store_testing.engineOf(storage.testingLane()).mysql.state.testing_drop = .after_commit;
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expect(storage.stopSession(&stop, .{}).accepted.replayed);
            const mail = (try storage.nextDelivery()).?;
            try std.testing.expectEqualStrings(child.slice(), mail.target());
            try std.testing.expect(!try storage.acknowledgeDelivery(&mail, .{}));
            try std.testing.expect(storage.receiveStop(&mail, .{ .before_commit = true }) == .infrastructure_failure);
            try std.testing.expect(storage.isFenced());
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expect(!try storage.acknowledgeDelivery(&mail, .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox", .{}));
            if (case.engine == .mysql and !case.rerun) store_testing.engineOf(storage.testingLane()).mysql.state.testing_drop = .after_commit;
            try std.testing.expect(storage.receiveStop(&mail, .{}) == .applied);
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try submitTestMessage(&storage, &tmp, "fresh", "fresh", child.slice(), "after");
            try std.testing.expect(storage.receiveStop(&mail, .{}) == .replayed);
            try std.testing.expectError(error.InjectedCommitFailure, storage.acknowledgeDelivery(&mail, .{ .before_commit = true }));
            try std.testing.expect(storage.isFenced());
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE answer IS NULL", .{}));
            if (case.engine == .mysql and !case.rerun) store_testing.engineOf(storage.testingLane()).mysql.state.testing_drop = .after_commit;
            try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            const onward = (try storage.nextDelivery()).?;
            try std.testing.expectEqualStrings(leaf.slice(), onward.target());
            try store_testing.deliverStop(&storage, &onward);
            try std.testing.expect(try storage.nextDelivery() == null);
            try std.testing.expect(try storage.admitNextModelAttempt(.{}) != null);
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE parent_caused=1", .{}));
        }
    }.run);
}

test "stop delivery keeps conflicting mail pending across restart and fences acknowledgment" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const mail = try shared_fixtures.conflictingStop(&storage);
            try std.testing.expect(storage.receiveStop(&mail, .{}) == .conflict);
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            const head = (try storage.nextDelivery()).?;
            try std.testing.expectEqualStrings(mail.key.slice(), head.key.slice());
            try std.testing.expect(storage.receiveStop(&head, .{}) == .conflict);
            try std.testing.expectError(error.CorruptStore, storage.acknowledgeDelivery(&head, .{}));
            try std.testing.expect(storage.isFenced());
        }
    }.run);
}

test "stop delivery survives deletion of the sender and retires a missing target" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try configureTestSession(&storage, "parent");
            const first = try configureTestSession(&storage, "first");
            const second = try configureTestSession(&storage, "second");
            try store_testing.attach(&storage, parent.slice(), first.slice());
            try store_testing.attach(&storage, parent.slice(), second.slice());
            var stop = try completeSessionStop("in-flight", parent.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            const missing = (try storage.nextDelivery()).?;
            try store_testing.handDelete(&storage, "DELETE FROM session WHERE session_ref=?1", .{missing.target()});
            try std.testing.expect(storage.receiveStop(&missing, .{}) == .gone);
            try std.testing.expect(try storage.acknowledgeDelivery(&missing, .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_child WHERE retired=0", .{}));
            var later = try completeSessionStop("after-retirement", parent.slice());
            try std.testing.expect(storage.stopSession(&later, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE target_ref=?1", .{missing.target()}));
            try store_testing.handDelete(&storage, "DELETE FROM session WHERE session_ref=?1", .{parent.slice()});
            for (0..2) |_| {
                const next = (try storage.nextDelivery()).?;
                try store_testing.deliverStop(&storage, &next);
            }
            try std.testing.expect(try storage.nextDelivery() == null);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE answer=0", .{}));
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE answer=1", .{}));
        }
    }.run);
}

test "deferred stop commits release mail in pair order and each receipt selects only once" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try configureTestSession(&storage, "pair-parent");
            const child = try configureTestSession(&storage, "pair-child");
            try store_testing.attach(&storage, parent.slice(), child.slice());
            var first = try completeSessionStop("first-send", parent.slice());
            var second = try completeSessionStop("second-send", parent.slice());
            const deferral = storage.queue().deferOnThisThread();
            defer deferral.end();
            try std.testing.expect(try storage.nextDelivery() == null);
            try std.testing.expect(storage.stopSession(&first, .{}) == .accepted);
            try expectPeerCommitReleased(&storage);
            const head = (try storage.nextDelivery()).?;
            try std.testing.expect(storage.stopSession(&second, .{}) == .accepted);
            try std.testing.expect(storage.receiveStop(&head, .{}) == .applied);
            try expectPeerCommitReleased(&storage);
            const unacknowledged = (try storage.nextDelivery()).?;
            try std.testing.expectEqualStrings(head.key.slice(), unacknowledged.key.slice());
            try std.testing.expect(try storage.acknowledgeDelivery(&head, .{}));
            try expectPeerCommitReleased(&storage);
            const later = (try storage.nextDelivery()).?;
            try std.testing.expect(later.row.outbox_id.get() > head.row.outbox_id.get());
            try submitTestMessage(&storage, &tmp, "intervening", "intervening", child.slice(), "new work");
            try std.testing.expect(storage.receiveStop(&head, .{}) == .replayed);
            try store_testing.deliverStop(&storage, &later);
            try std.testing.expect(try storage.nextDelivery() == null);
            try std.testing.expect(try storage.admitNextModelAttempt(.{}) == null);
        }
    }.run);
}

fn expectPeerCommitReleased(storage: *Store) !void {
    if (storage.kind() == .mysql) try std.testing.expect(!store_testing.engineOf(storage.testingLane()).mysql.inTransaction());
}

test "a missing stop command answers gone without selecting fresh input in every receiver state" {
    try store_testing.forEachEngine(struct {
        const Receiver = enum { idle, queued, interrupted, relay };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Receiver)) |receiver| try check(case, receiver);
        }

        fn check(case: *store_testing.Case, receiver: Receiver) !void {
            errdefer std.debug.print("lost-receipt receiver: {s}\n", .{@tagName(receiver)});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try configureTestSession(&storage, "lost-parent");
            const child = try configureTestSession(&storage, "lost-child");
            try store_testing.attach(&storage, parent.slice(), child.slice());
            if (receiver == .relay) {
                const leaf = try configureTestSession(&storage, "lost-leaf");
                try store_testing.attach(&storage, child.slice(), leaf.slice());
            }
            if (receiver == .queued or receiver == .interrupted)
                try submitTestMessage(&storage, &tmp, "old", "old-input", child.slice(), "before");
            if (receiver == .interrupted) try std.testing.expect(try storage.admitNextModelAttempt(.{}) != null);
            var stop = try completeSessionStop("lost-receipt", parent.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            const mail = (try storage.nextDelivery()).?;
            try std.testing.expect(storage.receiveStop(&mail, .{}) == .applied);
            if (receiver == .interrupted) try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE interrupted_by_command_key=?1", .{mail.local_key.slice()}));
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try store_testing.handDelete(&storage, "DELETE FROM command WHERE command_key=?1", .{mail.key.slice()});
            try submitTestMessage(&storage, &tmp, "new", "fresh-input", child.slice(), "after");
            const deliveries: usize = if (receiver == .relay or receiver == .interrupted) 2 else 1;
            for (0..deliveries) |_| {
                const pending = (try storage.nextDelivery()).?;
                if (pending.row.kind == .ending) {
                    try std.testing.expect(receiver == .interrupted);
                    try std.testing.expect(try storage.receiveEnding(&pending, null, .{}) == .applied);
                    try std.testing.expect(try storage.acknowledgeDelivery(&pending, .{}));
                    try std.testing.expectEqual(@as(u64, 0), (try storage.inspectSessionForTesting(parent.slice())).pending_messages);
                    continue;
                }
                const duplicate = pending.key.eql(mail.key.slice());
                const result = storage.receiveStop(&pending, .{});
                const expected: @TypeOf(result) = if (duplicate) .gone else .applied;
                try std.testing.expectEqual(expected, result);
                try std.testing.expect(try storage.acknowledgeDelivery(&pending, .{}));
            }
            try std.testing.expect(try storage.nextDelivery() == null);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_child WHERE retired=1", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE answer=0 AND target_ref=?1", .{child.slice()}));
            try std.testing.expect(try storage.admitNextModelAttempt(.{}) != null);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE command_key='fresh-input' AND turn_id IS NOT NULL", .{}));
            if (receiver == .queued) try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE command_key='old-input' AND turn_id IS NULL", .{}));
        }
    }.run);
}

const ClaimedMail = shared_fixtures.ClaimedMail;

fn expectClaimCounts(storage: *Store, session: []const u8, open: u64, unstarted: u64) !void {
    var heads: [1]?@import("../../session_state.zig").State = undefined;
    try store_core.deriveHeadsForTesting(storage, &.{session[0..@import("../../session_id.zig").bytes].*}, &heads);
    try std.testing.expectEqual(open, heads[0].?.open_actions);
    try std.testing.expectEqual(unstarted, heads[0].?.unattempted);
    try std.testing.expectEqual(open, try store_testing.queryU64(storage, "SELECT open_action_count FROM session_state WHERE session_ref=?1", .{session}));
}

test "outbox claim survives reopen, skips ready picks and recovery, and answers once" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            const session = try shared_fixtures.configurePeerSender(&storage, "claimed");
            const first = try shared_fixtures.proposeMessageAgentCalls(&storage, &tmp, session.slice(), &.{ .{ .id = session.slice(), .text = "first" }, .{ .id = session.slice(), .text = "second" } });
            try ClaimedMail.seed(&storage, first, 1);
            const second = try shared_fixtures.nextMessageAgent(&storage);
            try std.testing.expect(second.action_id > first.action_id);
            try storage.close();
            opened = false;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            try std.testing.expectEqual(second, try shared_fixtures.nextMessageAgent(&storage));
            try std.testing.expect(!try storage.recoverOneUncertainAction(.empty()));
            try std.testing.expectError(error.StaleActionAttemptBinding, storage.succeedCoreCall(first, "stale", .{}));
            try std.testing.expectError(error.StaleActionAttemptBinding, storage.failCoreCall(first, "stale", .{}));
            try expectClaimCounts(&storage, session.slice(), 2, 1);
            var read: @import("../../action_read.zig").Read = undefined;
            try storage.readAction(&.{ .session = session, .action_id = first.action_id }, &read);
            try std.testing.expectEqual(.attempted, read.status.pending);
            const compared = try shared_fixtures.compareWorkForTesting(&storage, session.slice());
            try compared.status;
            const actions = compared.one.inputs.latest.?.actions;
            try std.testing.expectEqual(1, actions.running);
            try std.testing.expectEqual(try store_testing.queryU64(&storage, "SELECT updated_at FROM action_operation WHERE action_id=?1", .{first.action_id}), actions.oldest_running.?.at);
            const mail = (try storage.nextDelivery()).?;
            try std.testing.expectEqual(.message, mail.row.kind);
            try std.testing.expect(mail.ending == null and try storage.readReceipt(&mail) == null);
            try std.testing.expectError(error.CorruptStore, storage.receiveEnding(&mail, null, .{}));
            const receipt = try ClaimedMail.reply(&mail, true);
            try std.testing.expectError(error.InjectedCommitFailure, storage.recordReceipt(receipt, .{ .before_commit = true }));
            try storage.close();
            opened = false;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            const count = store_testing.queryU64;
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_outbox WHERE answer IS NULL AND reply_code IS NULL", .{}));
            const position = try count(&storage, "SELECT next_position FROM session_state", .{});
            try std.testing.expect(try storage.recordReceipt(receipt, .{}));
            try std.testing.expect(try storage.recordReceipt(try ClaimedMail.reply(&mail, false), .{}));
            try std.testing.expectEqual(position + 1, try count(&storage, "SELECT next_position FROM session_state", .{}));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_outbox WHERE answer=1 AND reply_code='delivered'", .{}));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='succeeded' AND peer_outbox_id=1 AND attempt_ordinal=0 AND attempt_at IS NULL", .{}));
            try expectClaimCounts(&storage, session.slice(), 1, 1);
            try std.testing.expectEqual(second, try shared_fixtures.nextMessageAgent(&storage));
        }
    }.run);
}

test "outbox pair head checks both births and stops at the requested row" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configurePeerSender(&storage, "pair");
            const first = try shared_fixtures.proposeMessageAgentCalls(&storage, &tmp, session.slice(), &.{ .{ .id = session.slice(), .text = "first" }, .{ .id = session.slice(), .text = "second" } });
            try ClaimedMail.seed(&storage, first, 1);
            const second = try shared_fixtures.nextMessageAgent(&storage);
            try ClaimedMail.seed(&storage, second, 2);
            const one = (try storage.nextDelivery()).?;
            var address = one.address();
            address.id = 2;
            var stale = address;
            stale.sender_seq += 1;
            try std.testing.expect(try storage.nextDeliveryOnPair(stale) == null);
            stale = address;
            stale.target_seq += 1;
            try std.testing.expect(try storage.nextDeliveryOnPair(stale) == null);
            const directed = (try storage.nextDeliveryOnPair(address)).?;
            try std.testing.expectEqualStrings(one.key.slice(), directed.key.slice());
            try std.testing.expectEqualStrings(one.local_key.slice(), directed.local_key.slice());
            try std.testing.expect(try storage.recordReceipt(try ClaimedMail.reply(&directed, false), .{}));
            try std.testing.expect(try storage.nextDeliveryOnPair(one.address()) == null);
            const two = (try storage.nextDelivery()).?;
            try std.testing.expectEqualStrings(two.key.slice(), (try storage.nextDeliveryOnPair(address)).?.key.slice());
            try std.testing.expectEqual(address.id, two.address().id);
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE answer=0 AND reply_code='session_archiving'", .{}));
        }
    }.run);
}

test "outbox claims hold direct and Session stop open across cancellation pages" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace: [protocol.max_workspace_bytes]u8 = undefined;
            var create = try completeConfiguration("stop-claim", "", try canonicalCwd(std.testing.io, &workspace), "model-a");
            create.configuration.tools = try .of(&.{ "message_agent", "stop_action" });
            const session = (try storage.configure(&create, .{})).accepted.session;
            try submitTestMessage(&storage, &tmp, "stop-claim-input", "stop-claim-key", session.slice(), "Send messages");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            var message: [64]u8 = undefined;
            const arguments = try std.fmt.bufPrint(&message, "{{\"id\":\"{s}\",\"text\":\"hi\"}}", .{session.slice()});
            const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments, .{});
            defer std.testing.allocator.free(encoded);
            var ids: [16][8]u8 = undefined;
            var calls: [ids.len]TestingCall = undefined;
            for (&calls, &ids, 0..) |*call, *buffer, i| {
                const id = try std.fmt.bufPrint(buffer, "call-{d}", .{i});
                call.* = .{
                    .item_id = id,
                    .name = if (i == 1) "stop_action" else "message_agent",
                    .encoded_call_id = id,
                    .decoded_call_id = id,
                    .encoded_arguments = if (i == 1) "{\\\"action\\\":\\\"1\\\"}" else encoded[1 .. encoded.len - 1],
                    .decoded_arguments = if (i == 1) "{\"action\":\"1\"}" else arguments,
                };
            }
            try settleCallsForTesting(&storage, &tmp, model, "stop-claim-calls", &calls);
            try std.testing.expectEqual(calls.len, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation", .{}));
            const target = try shared_fixtures.nextMessageAgent(&storage);
            _ = try storage.sendAgentMessage(target, session.slice(), .{});
            const source = (try storage.nextCoreWork(.fromFree(1, true))).?.action.binding;
            try std.testing.expect(try storage.stopAction(source, target.action_id, .{}) == .selected);
            try std.testing.expect((try shared_fixtures.nextMessageAgent(&storage)).action_id > source.action_id);
            var direct: @import("../../command_input.zig").ActionStopCommand = .{ .action_id = target.action_id };
            try direct.session.set(session.slice());
            try direct.key.set("direct-stop");
            try std.testing.expect(storage.requestActionStop(&direct, .{}).accepted.resolution == null);
            var stop = try completeSessionStop("stop-mail-turn", session.slice());
            try std.testing.expectEqual(.pending, storage.stopSession(&stop, .{}).accepted.completion);
            const count = store_testing.queryU64;
            try std.testing.expectEqual(15, try count(&storage, "SELECT count(DISTINCT acceptance_position) FROM action_operation WHERE resolution_code='cancelled'", .{}));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM turn WHERE outcome_code IS NULL", .{}));
            try expectClaimCounts(&storage, session.slice(), 1, 0);
            try std.testing.expect(try storage.nextCoreWork(.fromFree(1, true)) == null);
            const api = @import("../../diagnostic_read.zig");
            var request: api.Request = .{};
            try request.session.set(session.slice());
            var page: api.Page = undefined;
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(15, page.count);
            for (page.rows[0..page.count]) |row| {
                const action = row.subject.action;
                try std.testing.expect(action.id != target.action_id);
                try std.testing.expectEqual(.unattempted, action.edge);
                try std.testing.expectEqual(0, action.occurrence);
                try std.testing.expectEqual(.excluded, row.evidence.?.primary.effect);
            }
            const mail = (try storage.nextDelivery()).?;
            const failed: skills_fixture_domain.MessageCapture = .{ .failed = .{ .skill = .{ .code = .skill_text_invalid, .bytes = "invalid skill" } } };
            try std.testing.expectEqual(.applied, try store_testing.applyMessage(&storage, &mail, &failed, .{}));
            try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='failed' AND peer_outbox_id=1", .{}));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM turn WHERE outcome_code='cancelled'", .{}));
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(16, page.count);
            try std.testing.expect(page.next == null);
            var answered: usize = 0;
            for (page.rows[0..page.count]) |row| {
                const action = row.subject.action;
                if (action.id != target.action_id) continue;
                answered += 1;
                try std.testing.expectEqual(.attempted, action.edge);
                try std.testing.expectEqual(1, action.occurrence);
                try std.testing.expectEqual(.answered, row.evidence.?.primary.effect);
            }
            try std.testing.expectEqual(1, answered);
            try std.testing.expectEqual(.completed, storage.stopSession(&stop, .{}).accepted.completion);
            try expectClaimCounts(&storage, session.slice(), 0, 0);
        }
    }.run);
}

test "outbox completion requires the exact claim of the sender birth" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |old_birth| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configurePeerSender(&storage, "mail-identity");
                const binding = try shared_fixtures.proposeMessageAgent(&storage, &tmp, session.slice(), session.slice(), "hello");
                try ClaimedMail.seed(&storage, binding, 1);
                if (old_birth) {
                    try store_testing.exec(&storage, "UPDATE session_outbox SET sender_seq=0,origin_seq=0", .{});
                } else {
                    try store_testing.exec(&storage, "UPDATE session_outbox SET outbox_id=2", .{});
                }
                const mail = (try storage.nextDelivery()).?;
                const receipt = try ClaimedMail.reply(&mail, true);
                if (old_birth) {
                    try std.testing.expect(try storage.recordReceipt(receipt, .{}));
                    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE answer=1 AND reply_code='delivered'", .{}));
                } else {
                    try std.testing.expectError(error.CorruptStore, storage.recordReceipt(receipt, .{}));
                    try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_outbox WHERE answer IS NULL AND reply_code IS NULL", .{}));
                }
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE peer_outbox_id=1 AND resolution_code IS NULL", .{}));
            }
        }
    }.run);
}

test "message_agent delivery precedes a later stop on the same pair across deferred commits" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const sender = try shared_fixtures.configurePeerSender(&storage, "mail-parent");
            const target = try configureTestSession(&storage, "mail-child");
            try store_testing.attach(&storage, sender.slice(), target.slice());
            const action = try shared_fixtures.proposeMessageAgent(&storage, &tmp, sender.slice(), target.slice(), "ordered");
            const deferral = storage.queue().deferOnThisThread();
            defer deferral.end();
            try std.testing.expect(try storage.nextDelivery() == null);
            const sent = try storage.sendAgentMessage(action, target.slice(), .{});
            try expectPeerCommitReleased(&storage);
            var stop = try completeSessionStop("later-stop", sender.slice());
            try std.testing.expectEqual(.pending, storage.stopSession(&stop, .{}).accepted.completion);
            const first = (try storage.nextDelivery()).?;
            try std.testing.expectEqual(sent.queued.id, first.row.outbox_id.get());
            try std.testing.expectEqual(.applied, try store_testing.applyMessage(&storage, &first, null, .{}));
            try expectPeerCommitReleased(&storage);
            try std.testing.expectEqualStrings(first.key.slice(), (try storage.nextDelivery()).?.key.slice());
            try std.testing.expect(try storage.acknowledgeDelivery(&first, .{}));
            try expectPeerCommitReleased(&storage);
            try std.testing.expect(try storage.nextDeliveryOnPair(sent.queued) == null);
            const later = (try storage.nextDelivery()).?;
            try std.testing.expectEqual(.stop, later.row.kind);
            try std.testing.expect(later.row.outbox_id.get() > first.row.outbox_id.get());
            try store_testing.deliverStop(&storage, &later);
            try std.testing.expectEqual(.completed, storage.stopSession(&stop, .{}).accepted.completion);
        }
    }.run);
}

test "message_agent acceptance survives an archived target and lost commit replies" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const caller = try shared_fixtures.configurePeerSender(&storage, "archive-caller");
            const target = try configureTestSession(&storage, "archive-target");
            const action = try shared_fixtures.proposeMessageAgent(&storage, &tmp, caller.slice(), target.slice(), "saved");
            if (case.engine == .mysql and !case.rerun) store_testing.engineOf(storage.testingLane()).mysql.state.testing_drop = .after_commit;
            const sent = try storage.sendAgentMessage(action, target.slice(), .{});
            const mail = (try storage.nextDeliveryOnPair(sent.queued)).?;
            if (case.engine == .mysql and !case.rerun) store_testing.engineOf(storage.testingLane()).mysql.state.testing_drop = .after_commit;
            try std.testing.expectEqual(.applied, try store_testing.applyMessage(&storage, &mail, null, .{}));
            var archive: protocol.SessionArchiveCommand = .{};
            try archive.key.set("archive-between");
            try archive.session.set(target.slice());
            try std.testing.expect(storage.archiveSession(&archive, .{}) == .accepted);
            try std.testing.expectEqual(.replayed, try store_testing.applyMessage(&storage, &mail, null, .{}));
            if (case.engine == .mysql and !case.rerun) store_testing.engineOf(storage.testingLane()).mysql.state.testing_drop = .after_commit;
            try std.testing.expect(try storage.acknowledgeDelivery(&mail, .{}));
            const count = store_testing.queryU64;
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM session_outbox WHERE answer=1 AND reply_code='delivered'", .{}));
            try std.testing.expectEqual(1, try count(&storage, "SELECT count(*) FROM admission WHERE command_key=?1", .{mail.local_key.slice()}));
            const admission = try count(&storage, "SELECT admission_id FROM admission WHERE command_key=?1", .{mail.local_key.slice()});
            try std.testing.expectError(error.ContentIsText, storage.openPublicPart(caller.slice(), .{ .message = admission }, 0, 0));
        }
    }.run);
}
