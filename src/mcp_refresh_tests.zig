const std = @import("std");
const store = @import("store.zig");
const testing = store.testing;
const tools = @import("tools.zig");
const protocol = @import("protocol.zig");

const Records = [tools.built_in_tool_set.records.len + 2]tools.Record;
fn records() Records {
    return testing.hostToolRecordsWith(&.{
        .{ .name = "fetch_a", .owner = .mcp, .server = "docs", .description = "old a", .input_schema = "{}" },
        .{ .name = "fetch_b", .owner = .mcp, .server = "docs", .description = "old b", .input_schema = "{}" },
    });
}
fn hostToolSet(rows: []const tools.Record, digests: [][32]u8) tools.HostToolSet {
    for (rows, digests) |*row, *digest| digest.* = tools.recordDigest(row);
    return .{ .records = rows, .digests = digests };
}
fn revisions(storage: *store.Store, session: []const u8) !u64 {
    return testing.queryU64(storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1", .{session});
}
fn member(storage: *store.Store, session: []const u8, name: []const u8) !bool {
    return 1 == try testing.queryU64(storage, "SELECT count(*) FROM model_call o JOIN tool_set_member m ON m.tool_set_id=o.tool_set_id JOIN tool_record t ON t.tool_record_id=m.tool_record_id WHERE o.operation_id=(SELECT max(latest.operation_id) FROM model_call latest WHERE latest.session_ref=?1) AND t.name=?2", .{ session, name });
}
fn done(storage: *store.Store, tmp: *std.testing.TmpDir, binding: store.AttemptBinding) !void {
    try testing.settleItemsForTesting(storage, tmp, binding, &.{"{\"type\":\"message\",\"id\":\"done\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}"}, "done");
}

fn startChild(storage: *store.Store, tmp: *std.testing.TmpDir, parent: protocol.Bounded(protocol.max_session_bytes), selection: ?[]const []const u8, loaded: ?[]const []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    try testing.submitTestMessage(storage, tmp, "refresh-child-input", "refresh-child-input", parent.slice(), "start child");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store.settleCallsForTesting(storage, tmp, model, "refresh-child-call", &.{.{ .item_id = "child", .name = "start_agent", .encoded_call_id = "child", .decoded_call_id = "child", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
    const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
    var cwd: [protocol.max_workspace_bytes]u8 = undefined;
    var spec = try testing.completeConfiguration("unused", "", try testing.canonicalCwd(std.testing.io, &cwd), "model-a");
    spec.configuration.workspace = .{};
    spec.configuration.tools = if (selection) |names| try .of(names) else .{};
    if (loaded) |names| spec.configuration.loaded_tools = try .of(names);
    const Capture = struct {
        child: protocol.Bounded(protocol.max_session_bytes) = .{},
        fn call(context: *anyopaque, admission: store.Store.MessageAdmission) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.child.set(admission.session) catch unreachable;
        }
    };
    var capture: Capture = .{};
    try std.testing.expect(try storage.startAgent(action.binding, parent.slice(), "read a", true, &spec.configuration, .{ .context = &capture, .call = Capture.call }, .{}) == .started);
    const continuation = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
    try done(storage, tmp, continuation);
    return capture.child;
}

test "MCP offer projection covers identity changes removals additions and name narrowing" {
    try testing.forEachEngine(struct {
        fn run(engine: *testing.Case) !void {
            const Scenario = enum { unchanged, description, schema, server, owner, name, removed, mixed, added, builtins, narrowed, unloaded, key_namespace };
            var rounds: std.EnumArray(Scenario, u64) = .initFill(0);
            for (std.enums.values(Scenario)) |scenario| {
                errdefer std.debug.print("MCP refresh scenario {s}\n", .{@tagName(scenario)});
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var before_rows = records();
                var before_digests: [before_rows.len][32]u8 = undefined;
                const before = hostToolSet(&before_rows, &before_digests);
                var storage: store.Store = undefined;
                try testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = &before });
                defer storage.close() catch unreachable;
                var cwd: [protocol.max_workspace_bytes]u8 = undefined;
                var configure = try testing.completeConfiguration("refresh-config", "", try testing.canonicalCwd(std.testing.io, &cwd), "model-a");
                configure.configuration.tools = try .of(if (scenario == .builtins) &.{"bash"} else if (scenario == .narrowed) &.{ "fetch_a", "fetch_b", "start_agent" } else &.{ "fetch_a", "fetch_b", "find_tools" });
                if (scenario == .unloaded) configure.configuration.loaded_tools = try .of(&.{"find_tools"});
                var session = (try storage.configure(&configure, .{})).accepted.session;
                if (scenario == .narrowed) session = try startChild(&storage, &tmp, session, &.{"fetch_a"}, null);
                try testing.submitTestMessage(&storage, &tmp, "refresh-first", "refresh-first", session.slice(), "start");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try done(&storage, &tmp, first);
                if (scenario == .key_namespace) {
                    var patch: @import("wire_request.zig").ConfigureCommand = .{};
                    var key: [96]u8 = undefined;
                    try patch.key.set(try std.fmt.bufPrint(&key, "rui.core/mcp_tools/{s}/2", .{session.slice()}));
                    patch.session = session;
                    patch.configuration.tools = try .of(&.{"fetch_a"});
                    try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                }
                var after_rows = records();
                const a = before.find("fetch_a").?;
                const b = before.find("fetch_b").?;
                var remove: ?usize = null;
                switch (scenario) {
                    .description, .unloaded => after_rows[a].description = "new a",
                    .schema => after_rows[a].input_schema = "{\"type\":\"object\"}",
                    .server => after_rows[a].server = "moved",
                    .owner => {
                        after_rows[a].owner = .rui;
                        after_rows[a].server = "";
                    },
                    .name => {
                        after_rows[a].name = "fetch_new";
                        after_rows[a].remote_name = "fetch_new";
                    },
                    .removed => remove = a,
                    .mixed => {
                        after_rows[a].description = "new a";
                        remove = b;
                    },
                    .builtins, .narrowed, .key_namespace => after_rows[b].description = "new b",
                    .unchanged, .added => {},
                }
                if (scenario == .added) {
                    var missing = records();
                    missing[a] = missing[missing.len - 1];
                    testing.sortHostToolRecords(missing[0 .. missing.len - 1]);
                    var digests: [missing.len - 1][32]u8 = undefined;
                    const absent = hostToolSet(missing[0 .. missing.len - 1], &digests);
                    try store.opening.saveHostToolSet(&storage, &absent);
                    try testing.submitTestMessage(&storage, &tmp, "refresh-missing", "refresh-missing", session.slice(), "missing");
                    const missing_call = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try std.testing.expect(!try member(&storage, session.slice(), "fetch_a"));
                    try done(&storage, &tmp, missing_call);
                }
                var count = after_rows.len;
                if (remove) |index| {
                    count -= 1;
                    after_rows[index] = after_rows[count];
                }
                testing.sortHostToolRecords(after_rows[0..count]);
                var after_digests: [after_rows.len][32]u8 = undefined;
                const after = hostToolSet(after_rows[0..count], after_digests[0..count]);
                if (scenario == .owner) {
                    try std.testing.expectError(error.InvalidHostToolSet, store.opening.saveHostToolSet(&storage, &after));
                    continue;
                }
                try store.opening.saveHostToolSet(&storage, &after);
                const old_count = try revisions(&storage, session.slice());
                try testing.submitTestMessage(&storage, &tmp, "refresh-next", "refresh-next", session.slice(), "next");
                if (scenario == .mixed) {
                    try std.testing.expectError(error.InjectedAttemptCommitFailure, storage.admitNextModelAttempt(.{ .attempt_before_commit = true }));
                    try storage.close();
                    try testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = &after });
                    try std.testing.expectEqual(old_count, try revisions(&storage, session.slice()));
                }
                const rounds_before = storage.testing_content_work.rounds;
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                rounds.set(scenario, storage.testing_content_work.rounds - rounds_before);
                try std.testing.expectEqual(old_count, try revisions(&storage, session.slice()));
                const changed = switch (scenario) {
                    .description, .schema, .server, .owner, .name, .removed, .mixed => true,
                    .unchanged, .added, .builtins, .narrowed, .unloaded, .key_namespace => false,
                };
                try std.testing.expectEqual(@as(u64, @intFromBool(!changed)), try testing.queryU64(&storage, testing.head_settings ++ "SELECT count(*) FROM model_call o JOIN head_settings s ON s.session_ref=o.session_ref WHERE o.operation_id=?1 AND o.tool_set_id=coalesce(s.loaded_tool_set_id,s.tool_set_id)", .{next.operation_id}));
                const offers_a = switch (scenario) {
                    .builtins, .removed, .name, .server, .unloaded => false,
                    else => true,
                };
                try std.testing.expectEqual(offers_a, try member(&storage, session.slice(), "fetch_a"));
                try std.testing.expect(!try member(&storage, session.slice(), "fetch_new"));
                if (offers_a) {
                    try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM model_call o JOIN tool_set_member m ON m.tool_set_id=o.tool_set_id JOIN tool_record t ON t.tool_record_id=m.tool_record_id JOIN store h ON h.slot=1 JOIN tool_set_member hm ON hm.tool_set_id=h.host_tool_set_id AND hm.tool_record_id=m.tool_record_id WHERE o.operation_id=?1 AND t.name='fetch_a'", .{next.operation_id}));
                }
                try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND settings_revision=1", .{first.operation_id}));
                if (scenario == .narrowed) continue;
                if (scenario == .removed) {
                    try store.settleCallsForTesting(&storage, &tmp, next, "refresh-removed-call", &.{.{ .item_id = "removed", .name = "fetch_a", .encoded_call_id = "removed", .decoded_call_id = "removed", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
                    try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM model_output_item WHERE operation_id=?1 AND rejection_code='unknown_tool'", .{next.operation_id}));
                    const removed_text = protocol.contentDigest(tools.removed_tool_result);
                    try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM model_output_item mc JOIN content c ON c.content_id=mc.rejection_content_id WHERE mc.operation_id=?1 AND c.digest=?2", .{ next.operation_id, testing.Blob{ .bytes = &removed_text } }));
                    const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try done(&storage, &tmp, continuation);
                } else try done(&storage, &tmp, next);
                const saved_count = try revisions(&storage, session.slice());
                try testing.submitTestMessage(&storage, &tmp, "refresh-again", "refresh-again", session.slice(), "again");
                const again = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(saved_count, try revisions(&storage, session.slice()));
                try done(&storage, &tmp, again);
                try std.testing.expect(!storage.isFenced());
            }
            try std.testing.expect(rounds.get(.builtins) > rounds.get(.unchanged));
            try std.testing.expectEqual(rounds.get(.builtins), rounds.get(.unloaded));
            try std.testing.expect(rounds.get(.description) > rounds.get(.unchanged));
        }
    }.run);
}

fn intended(storage: *store.Store, session: []const u8, name: []const u8, comptime loaded: bool) !bool {
    const sql = if (loaded)
        testing.head_settings ++ "SELECT count(*) FROM head_settings s JOIN tool_set_member m ON m.tool_set_id=coalesce(s.loaded_tool_set_id,s.tool_set_id) JOIN tool_record t ON t.tool_record_id=m.tool_record_id WHERE s.session_ref=?1 AND t.name=?2"
    else
        testing.head_settings ++ "SELECT count(*) FROM head_settings s JOIN tool_set_member m ON m.tool_set_id=s.tool_set_id JOIN tool_record t ON t.tool_record_id=m.tool_record_id WHERE s.session_ref=?1 AND t.name=?2";
    return 1 == try testing.queryU64(storage, sql, .{ session, name });
}

test "MCP intent removal return crosses explicit equal and changed tools and loaded tools" {
    try testing.forEachEngine(struct {
        fn run(engine: *testing.Case) !void {
            const Field = enum { tools, loaded_tools, omitted };
            for (std.enums.values(Field)) |field| for ([_]bool{ false, true }) |changed| {
                errdefer std.debug.print("intent field={s} changed={}\n", .{ @tagName(field), changed });
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var rows = records();
                var digests: [rows.len][32]u8 = undefined;
                const full = hostToolSet(&rows, &digests);
                var storage: store.Store = undefined;
                try testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = &full });
                defer storage.close() catch unreachable;
                var cwd: [protocol.max_workspace_bytes]u8 = undefined;
                var config = try testing.completeConfiguration("intent-create", "", try testing.canonicalCwd(std.testing.io, &cwd), "model-a");
                config.configuration.tools = try .of(&.{ "fetch_a", "fetch_b", "find_tools" });
                const session = (try storage.configure(&config, .{})).accepted.session;
                try testing.submitTestMessage(&storage, &tmp, "intent-first", "intent-first", session.slice(), "first");
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try done(&storage, &tmp, first);
                var missing_rows = records();
                const a = full.find("fetch_a").?;
                missing_rows[a] = missing_rows[missing_rows.len - 1];
                testing.sortHostToolRecords(missing_rows[0 .. missing_rows.len - 1]);
                var missing_digests: [missing_rows.len - 1][32]u8 = undefined;
                const missing = hostToolSet(missing_rows[0 .. missing_rows.len - 1], &missing_digests);
                try store.opening.saveHostToolSet(&storage, &missing);
                try testing.submitTestMessage(&storage, &tmp, "intent-missing", "intent-missing", session.slice(), "missing");
                const absent = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expect(!try member(&storage, session.slice(), "fetch_a"));
                try std.testing.expect(try intended(&storage, session.slice(), "fetch_a", false));
                try std.testing.expect(try intended(&storage, session.slice(), "fetch_a", true));
                try std.testing.expectEqual(@as(u64, 1), try revisions(&storage, session.slice()));
                try done(&storage, &tmp, absent);
                var patch: @import("wire_request.zig").ConfigureCommand = .{ .session = session };
                var key: [96]u8 = undefined;
                try patch.key.set(try std.fmt.bufPrint(&key, "rui.core/mcp_tools/{s}/2", .{session.slice()}));
                switch (field) {
                    .tools => patch.configuration.tools = try .of(if (changed) &.{"fetch_b"} else &.{ "fetch_b", "find_tools" }),
                    .loaded_tools => patch.configuration.loaded_tools = try .of(if (changed) &.{"find_tools"} else &.{ "fetch_b", "find_tools" }),
                    .omitted => if (changed) {
                        patch.configuration.label.state = .value;
                        try patch.configuration.label.value.set("not tool intent");
                    },
                }
                try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                try testing.submitTestMessage(&storage, &tmp, "intent-patched", "intent-patched", session.slice(), "patched");
                const patched = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(field != .loaded_tools or !changed, try member(&storage, session.slice(), "fetch_b"));
                try std.testing.expectEqual(field != .tools or !changed, try member(&storage, session.slice(), "find_tools"));
                try done(&storage, &tmp, patched);
                rows[a].description = "returned a";
                const returned = hostToolSet(&rows, &digests);
                try storage.close();
                try testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = &returned });
                try testing.submitTestMessage(&storage, &tmp, "intent-return", "intent-return", session.slice(), "returned");
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(field == .omitted, try member(&storage, session.slice(), "fetch_a"));
                try std.testing.expectEqual(field != .tools, try intended(&storage, session.slice(), "fetch_a", false));
                try std.testing.expectEqual(field == .omitted, try intended(&storage, session.slice(), "fetch_a", true));
                try std.testing.expectEqual(@as(u64, 2), try revisions(&storage, session.slice()));
                try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM model_call o JOIN tool_set_member m ON m.tool_set_id=o.tool_set_id JOIN tool_record t ON t.tool_record_id=m.tool_record_id JOIN content c ON c.content_id=t.description_content_id WHERE o.operation_id=?1 AND t.name='fetch_a' AND c.digest=?2", .{ first.operation_id, testing.Blob{ .bytes = &protocol.contentDigest("old a") } }));
                try done(&storage, &tmp, next);
                try std.testing.expect(!storage.isFenced());
            };
        }
    }.run);
}

test "MCP parent creation narrows configured intent and saves no derived offer at either door" {
    try testing.forEachEngine(struct {
        fn run(engine: *testing.Case) !void {
            const Door = enum { configure, start_agent };
            const Loaded = enum { omitted, explicit_all, explicit_subset };
            const Intent = struct {
                tools: u64,
                loaded: u64,
                fn read(storage: *store.Store, session: []const u8) !@This() {
                    return .{
                        .tools = try testing.queryU64(storage, testing.head_settings ++ "SELECT tool_set_id FROM head_settings session WHERE session_ref=?1", .{session}),
                        .loaded = try testing.queryU64(storage, testing.head_settings ++ "SELECT coalesce(loaded_tool_set_id,0) FROM head_settings session WHERE session_ref=?1", .{session}),
                    };
                }
            };
            for (std.enums.values(Door)) |door| for (std.enums.values(Loaded)) |loaded| {
                const offers_fetch_b = loaded != .explicit_subset;
                errdefer std.debug.print("parent intent door={s} loaded={s}\n", .{ @tagName(door), @tagName(loaded) });
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var rows = records();
                var digests: [rows.len][32]u8 = undefined;
                const full = hostToolSet(&rows, &digests);
                var storage: store.Store = undefined;
                try testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = &full });
                defer storage.close() catch unreachable;
                var cwd: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try testing.canonicalCwd(std.testing.io, &cwd);
                var create = try testing.completeConfiguration("parent-intent-create", "", workspace, "model-a");
                create.configuration.tools = try .of(&.{ "fetch_a", "fetch_b", "find_tools", "start_agent" });
                create.configuration.loaded_tools = try .of(&.{ "find_tools", "start_agent" });
                const parent = (try storage.configure(&create, .{})).accepted.session;
                const parent_intent = try Intent.read(&storage, parent.slice());

                var missing_rows = records();
                missing_rows[full.find("fetch_b").?].description = "creation b";
                const a = full.find("fetch_a").?;
                missing_rows[a] = missing_rows[missing_rows.len - 1];
                testing.sortHostToolRecords(missing_rows[0 .. missing_rows.len - 1]);
                var missing_digests: [missing_rows.len - 1][32]u8 = undefined;
                const missing = hostToolSet(missing_rows[0 .. missing_rows.len - 1], &missing_digests);
                try store.opening.saveHostToolSet(&storage, &missing);
                try testing.submitTestMessage(&storage, &tmp, "parent-intent-task", "parent-intent-task", parent.slice(), "create a child");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expect(!try member(&storage, parent.slice(), "fetch_a"));
                try std.testing.expect(!try member(&storage, parent.slice(), "fetch_b"));
                try std.testing.expect(try intended(&storage, parent.slice(), "fetch_a", false));
                try std.testing.expect(try intended(&storage, parent.slice(), "fetch_b", false));

                var child_spec = try testing.completeConfiguration("parent-intent-child", "", workspace, "model-a");
                child_spec.configuration.workspace = .{};
                child_spec.configuration.tools = try .of(&.{ "fetch_b", "find_tools" });
                switch (loaded) {
                    .omitted => {},
                    .explicit_all => child_spec.configuration.loaded_tools = child_spec.configuration.tools,
                    .explicit_subset => child_spec.configuration.loaded_tools = try .of(&.{"find_tools"}),
                }
                const child = switch (door) {
                    .configure => child: {
                        child_spec.configuration.parent.state = .value;
                        try child_spec.configuration.parent.value.set(parent.slice());
                        var unavailable = child_spec;
                        try unavailable.key.set("parent-intent-unavailable");
                        unavailable.configuration.tools = try .of(&.{"fetch_a"});
                        const refused = try storage.configure(&unavailable, .{});
                        try std.testing.expect(refused == .rejected);
                        try std.testing.expectEqual(protocol.ConfigurationRejection.unknown_tool, refused.rejected.code);
                        const reply = try storage.configure(&child_spec, .{});
                        try std.testing.expect(reply == .accepted);
                        try done(&storage, &tmp, model);
                        try testing.submitTestMessage(&storage, &tmp, "child-intent-task", "child-intent-task", reply.accepted.session.slice(), "read b");
                        break :child reply.accepted.session;
                    },
                    .start_agent => child: {
                        try store.settleCallsForTesting(&storage, &tmp, model, "parent-intent-call", &.{.{ .item_id = "child", .name = "start_agent", .encoded_call_id = "child", .decoded_call_id = "child", .encoded_arguments = "{}", .decoded_arguments = "{}" }});
                        const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                        const Capture = struct {
                            child: protocol.Bounded(protocol.max_session_bytes) = .{},
                            fn call(context: *anyopaque, admission: store.Store.MessageAdmission) void {
                                const self: *@This() = @ptrCast(@alignCast(context));
                                self.child.set(admission.session) catch unreachable;
                            }
                        };
                        var capture: Capture = .{};
                        try std.testing.expect(try storage.startAgent(action.binding, parent.slice(), "read b", true, &child_spec.configuration, .{ .context = &capture, .call = Capture.call }, .{}) == .started);
                        const continuation = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
                        try done(&storage, &tmp, continuation);
                        break :child capture.child;
                    },
                };
                const child_intent = try Intent.read(&storage, child.slice());
                try std.testing.expect(try intended(&storage, child.slice(), "fetch_b", false));
                try std.testing.expect(!try intended(&storage, child.slice(), "fetch_a", false));
                try std.testing.expectEqual(offers_fetch_b, try intended(&storage, child.slice(), "fetch_b", true));
                try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM session WHERE session_ref=?1 AND parent_ref=?2", .{ child.slice(), parent.slice() }));
                const first = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM model_call WHERE operation_id=?1 AND session_ref=?2", .{ first.operation_id, child.slice() }));
                try std.testing.expectEqual(offers_fetch_b, try member(&storage, child.slice(), "fetch_b"));
                try done(&storage, &tmp, first);

                try store.opening.saveHostToolSet(&storage, &tools.built_in_tool_set);
                try testing.submitTestMessage(&storage, &tmp, "child-intent-missing", "child-intent-missing", child.slice(), "b is missing");
                const absent = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expect(!try member(&storage, child.slice(), "fetch_b"));
                try std.testing.expect(try intended(&storage, child.slice(), "fetch_b", false));
                try done(&storage, &tmp, absent);
                rows[full.find("fetch_b").?].description = "returned b";
                const returned = hostToolSet(&rows, &digests);
                try storage.close();
                try testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = &returned });
                try testing.submitTestMessage(&storage, &tmp, "child-intent-return", "child-intent-return", child.slice(), "b returned");
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expect(!try member(&storage, child.slice(), "fetch_b"));
                try std.testing.expect(!try member(&storage, child.slice(), "fetch_a"));
                try done(&storage, &tmp, next);
                try store.opening.saveHostToolSet(&storage, &missing);
                try testing.submitTestMessage(&storage, &tmp, "child-intent-exact", "child-intent-exact", child.slice(), "exact b");
                const exact = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(offers_fetch_b, try member(&storage, child.slice(), "fetch_b"));
                try done(&storage, &tmp, exact);
                for ([_]struct { session: []const u8, saved: @TypeOf(child_intent) }{
                    .{ .session = parent.slice(), .saved = parent_intent },
                    .{ .session = child.slice(), .saved = child_intent },
                }) |expected| {
                    const saved = try Intent.read(&storage, expected.session);
                    try std.testing.expectEqualDeep(expected.saved, saved);
                    try std.testing.expectEqual(@as(u64, 1), try revisions(&storage, expected.session));
                    try std.testing.expectEqual(@as(u64, 1), try testing.queryU64(&storage, "SELECT count(*) FROM session_revision WHERE session_ref=?1 AND tool_set_id=?2 AND coalesce(loaded_tool_set_id,0)=?3", .{ expected.session, saved.tools, saved.loaded }));
                }
                try std.testing.expectEqual(@as(u64, @intFromBool(offers_fetch_b)), try testing.queryU64(&storage, "SELECT count(*) FROM model_call o JOIN tool_set_member m ON m.tool_set_id=o.tool_set_id JOIN tool_record t ON t.tool_record_id=m.tool_record_id JOIN content c ON c.content_id=t.description_content_id WHERE o.operation_id=?1 AND t.name='fetch_b' AND c.digest=?2", .{ first.operation_id, testing.Blob{ .bytes = &protocol.contentDigest("creation b") } }));
                try std.testing.expectEqual(@as(u64, 0), try testing.queryU64(&storage, "SELECT count(*) FROM model_call o JOIN tool_set_member m ON m.tool_set_id=o.tool_set_id JOIN tool_record t ON t.tool_record_id=m.tool_record_id JOIN content c ON c.content_id=t.description_content_id WHERE o.operation_id=?1 AND t.name='fetch_b' AND c.digest=?2", .{ next.operation_id, testing.Blob{ .bytes = &protocol.contentDigest("returned b") } }));
                try std.testing.expect(!storage.isFenced());
            };
        }
    }.run);
}

test "MCP find_tools expands loaded intent without losing or inventing unavailable names" {
    try testing.forEachEngine(struct {
        fn run(engine: *testing.Case) !void {
            for ([_]bool{ false, true }) |a_loaded| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                var rows = records();
                var digests: [rows.len][32]u8 = undefined;
                const full = hostToolSet(&rows, &digests);
                var storage: store.Store = undefined;
                try testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = &full });
                defer storage.close() catch unreachable;
                var cwd: [protocol.max_workspace_bytes]u8 = undefined;
                var config = try testing.completeConfiguration("load-intent-create", "", try testing.canonicalCwd(std.testing.io, &cwd), "model-a");
                config.configuration.tools = try .of(&.{ "fetch_a", "fetch_b", "find_tools" });
                config.configuration.loaded_tools = try .of(if (a_loaded) &.{ "fetch_a", "find_tools" } else &.{"find_tools"});
                const session = (try storage.configure(&config, .{})).accepted.session;
                var missing_rows = records();
                missing_rows[full.find("fetch_a").?] = missing_rows[missing_rows.len - 1];
                testing.sortHostToolRecords(missing_rows[0 .. missing_rows.len - 1]);
                var missing_digests: [missing_rows.len - 1][32]u8 = undefined;
                const missing = hostToolSet(missing_rows[0 .. missing_rows.len - 1], &missing_digests);
                try store.opening.saveHostToolSet(&storage, &missing);
                try testing.submitTestMessage(&storage, &tmp, "load-intent-start", "load-intent-start", session.slice(), "find");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try store.settleCallsForTesting(&storage, &tmp, model, "load-intent-call", &.{.{ .item_id = "find", .name = "find_tools", .encoded_call_id = "find", .decoded_call_id = "find", .encoded_arguments = "{\\\"words\\\":\\\"fetch_b\\\"}", .decoded_arguments = "{\"words\":\"fetch_b\"}" }});
                const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                const found = try @import("find_tools.zig").read(&storage, arena.allocator(), &input);
                try @import("find_tools.zig").settle(&storage, &input, &found, null, arena.allocator(), .{});
                try std.testing.expectEqual(a_loaded, try intended(&storage, session.slice(), "fetch_a", true));
                try std.testing.expect(try intended(&storage, session.slice(), "fetch_b", true));
                const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expect(!try member(&storage, session.slice(), "fetch_a"));
                try std.testing.expect(try member(&storage, session.slice(), "fetch_b"));
                try done(&storage, &tmp, continuation);
                try store.opening.saveHostToolSet(&storage, &full);
                try testing.submitTestMessage(&storage, &tmp, "load-intent-return", "load-intent-return", session.slice(), "return");
                const returned = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(a_loaded, try member(&storage, session.slice(), "fetch_a"));
                try std.testing.expect(try member(&storage, session.slice(), "fetch_b"));
                try std.testing.expectEqual(@as(u64, 2), try revisions(&storage, session.slice()));
                try done(&storage, &tmp, returned);
            }
        }
    }.run);
}

test "MCP find_tools discovers live additions under root defaults and respects a child grant" {
    try testing.forEachEngine(struct {
        fn run(engine: *testing.Case) !void {
            const Scenario = enum { fresh, existing, partial, restricted, reconfigured, child_default, granted_child, narrowed, restricted_parent };
            for (std.enums.values(Scenario)) |scenario| {
                errdefer std.debug.print("MCP discovery {s}\n", .{@tagName(scenario)});
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
                defer arena.deinit();
                const alloc = arena.allocator();
                const extra: usize = if (scenario == .existing) 1300 else 0;
                const base = records();
                const rows = try alloc.alloc(tools.Record, base.len + extra);
                @memcpy(rows[0..base.len], &base);
                for (rows[base.len..], 0..) |*record, index| {
                    record.* = .{ .name = try std.fmt.allocPrint(alloc, "docs_{d}", .{index}), .owner = .mcp, .server = "docs", .description = "other", .input_schema = "{}" };
                }
                if (extra != 0) {
                    const docs = rows[base.len..];
                    for (docs[0..6]) |*record| record.description = "Fetch_A";
                    docs[6].name = "fetch_page_c810532d";
                    docs[6].remote_name = "fetch.page";
                    docs[7].name = "last_fetch_a";
                }
                testing.sortHostToolRecords(rows);
                const full = hostToolSet(rows, try alloc.alloc([32]u8, rows.len));
                var storage: store.Store = undefined;
                const initially_installed = scenario == .fresh or scenario == .granted_child;
                try testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = if (initially_installed) &full else &tools.built_in_tool_set });
                defer storage.close() catch unreachable;
                var cwd: [protocol.max_workspace_bytes]u8 = undefined;
                var config = try testing.completeConfiguration("discover-create", "", try testing.canonicalCwd(std.testing.io, &cwd), "model-a");
                config.configuration.tools = switch (scenario) {
                    .granted_child => try .of(&.{ "fetch_a", "find_tools", "start_agent" }),
                    .restricted, .restricted_parent => try .of(&.{ "find_tools", "start_agent" }),
                    else => .{},
                };
                if (scenario == .partial) config.configuration.loaded_tools = try .of(&.{"find_tools"});
                var session = (try storage.configure(&config, .{})).accepted.session;
                if (scenario == .reconfigured) {
                    var patch: @import("wire_request.zig").ConfigureCommand = .{};
                    try patch.key.set("discover-restrict");
                    patch.session = session;
                    patch.configuration.tools = try .of(&.{"find_tools"});
                    try std.testing.expect(try storage.configure(&patch, .{}) == .accepted);
                }
                switch (scenario) {
                    .granted_child => session = try startChild(&storage, &tmp, session, &.{ "fetch_a", "find_tools" }, &.{"find_tools"}),
                    .child_default, .restricted_parent, .narrowed => session = try startChild(&storage, &tmp, session, if (scenario == .narrowed) &.{"find_tools"} else null, null),
                    else => try testing.submitTestMessage(&storage, &tmp, "discover-start", "discover-start", session.slice(), "find"),
                }
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expect(!try member(&storage, session.slice(), "fetch_a"));
                if (!initially_installed) try store.opening.saveHostToolSet(&storage, &full);
                try store.settleCallsForTesting(&storage, &tmp, model, "discover-call", &.{.{ .item_id = "find", .name = "find_tools", .encoded_call_id = "find", .decoded_call_id = "find", .encoded_arguments = "{\\\"words\\\":\\\"fetch_a FETCH.PAGE\\\"}", .decoded_arguments = "{\"words\":\"fetch_a FETCH.PAGE\"}" }});
                const input = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
                const found = try @import("find_tools.zig").read(&storage, arena.allocator(), &input);
                var search = std.heap.FixedBufferAllocator.init(try alloc.alloc(u8, 512 * 1024));
                try @import("find_tools.zig").settle(&storage, &input, &found, null, search.allocator(), .{});
                const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const permitted = switch (scenario) {
                    .fresh, .existing, .partial, .granted_child => true,
                    else => false,
                };
                try std.testing.expectEqual(permitted, try member(&storage, session.slice(), "fetch_a"));
                try std.testing.expect(!try member(&storage, session.slice(), "fetch_b"));
                if (extra != 0) {
                    try std.testing.expect(try member(&storage, session.slice(), "docs_5"));
                    try std.testing.expect(try member(&storage, session.slice(), "fetch_page_c810532d"));
                    try std.testing.expect(!try member(&storage, session.slice(), "last_fetch_a"));
                }
                if (scenario == .partial) try std.testing.expect(!try member(&storage, session.slice(), "bash"));
                try done(&storage, &tmp, continuation);
            }
        }
    }.run);
}
