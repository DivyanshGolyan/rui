const std = @import("std");
const protocol = @import("protocol.zig");
const wire_request = @import("wire_request.zig");
const protocol_reply = @import("protocol_reply.zig");
const tool_defs = @import("tools.zig");
const store = @import("store.zig");

const Approval = struct {
    action: u64,
    tool: @import("session_view.zig").ActionTool,
    bytes: [512]u8 = undefined,
    len: usize = 0,

    pub fn feed(self: *@This(), bytes: []const u8) !void {
        @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    fn text(self: *const @This()) []const u8 {
        return @import("testing/row_text.zig").visible(self.bytes[0..self.len]);
    }
};

fn captureCurrent(storage: *store.Store, tmp: *std.testing.TmpDir, session: []const u8, scratch: std.Io.File) !protocol_reply.Current {
    const report = try store.testingSessionReportWithProfile(storage, tmp, session, 1024 * 1024, .current);
    defer std.testing.allocator.free(report);
    try scratch.setLength(std.testing.io, 0);
    try scratch.writePositionalAll(std.testing.io, report, 0);
    const decoded = try protocol_reply.CurrentReply.decode(std.testing.io, scratch, session, .{ .report = .{ .bytes = report.len } });
    return decoded.current;
}

fn pendingApproval(storage: *store.Store, tmp: *std.testing.TmpDir, session: []const u8, expected_arguments: []const u8) !?Approval {
    const View = @import("session_view.zig");
    const scratch = try tmp.dir.createFile(std.testing.io, "approval-scratch", .{ .read = true });
    defer scratch.close(std.testing.io);
    const observed = try captureCurrent(storage, tmp, session, scratch);
    const action = observed.first_action orelse return null;
    try std.testing.expectEqual(1, observed.actionable_count);
    const tool = (try View.actionToolFromCapture(&observed, std.testing.io, scratch, action)).?;
    const reference = try storage.actionArguments(session, action);
    var saved_arguments: store.ContentReader = undefined;
    saved_arguments.open(try storage.openContent(storage.bind(), reference));
    defer saved_arguments.close();
    var arguments: [64]u8 = undefined;
    const count = try saved_arguments.read(0, &arguments);
    try std.testing.expectEqualStrings(expected_arguments, arguments[0..count]);
    try scratch.setLength(std.testing.io, 0);
    try scratch.writePositionalAll(std.testing.io, arguments[0..count], 0);
    var card: Approval = .{ .action = action, .tool = tool };
    try View.renderPermissionArguments(std.testing.io, scratch, &card, false, true, &tool, "/w");
    return card;
}

fn mcpSession(storage: *store.Store, tmp: *std.testing.TmpDir, mode: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    var workspace: [protocol.max_workspace_bytes]u8 = undefined;
    var config = try store.testingCompleteConfiguration("config", "", try store.testingCanonicalCwd(std.testing.io, &workspace), "model-a");
    config.configuration.tools = try .of(&.{ "configure_mcp_server", "list_mcp_servers" });
    config.configuration.permission_mode.state = .value;
    try config.configuration.permission_mode.value.set(mode);
    const session = (try storage.configure(&config, .{})).accepted.session;
    try store.testingSubmitMessage(storage, tmp, "input", "message", session.slice(), "List and reload servers.");
    return session;
}

test "MCP ask approval skips already allowed and withdrawn Actions without retargeting a sibling" {
    const View = @import("session_view.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: store.Store = undefined;
    try store.testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try mcpSession(&storage, &tmp, "ask");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store.settleCallsForTesting(&storage, &tmp, model, "calls", &.{
        .{ .item_id = "first", .name = "configure_mcp_server", .encoded_call_id = "first", .decoded_call_id = "first", .encoded_arguments = "{\\\"operation\\\":\\\"reload\\\"}", .decoded_arguments = "{\"operation\":\"reload\"}" },
        .{ .item_id = "next", .name = "configure_mcp_server", .encoded_call_id = "next", .decoded_call_id = "next", .encoded_arguments = "{\\\"operation\\\":\\\"reload\\\"}", .decoded_arguments = "{\"operation\":\"reload\"}" },
    });
    const scratch = try tmp.dir.createFile(std.testing.io, "current", .{ .read = true });
    defer scratch.close(std.testing.io);
    const before = try captureCurrent(&storage, &tmp, session.slice(), scratch);
    try std.testing.expectEqual(2, before.action_total);
    try std.testing.expectEqual(1, before.actionable_count);
    const first = before.first_action.?;
    var allow: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = first, .decision = .allow_once };
    try allow.key.set("allow");
    try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
    const preparing = try captureCurrent(&storage, &tmp, session.slice(), scratch);
    try std.testing.expectEqual(2, preparing.action_total);
    try std.testing.expectEqual(0, preparing.actionable_count);
    try std.testing.expectEqual(null, preparing.first_action);
    const pending = (try storage.nextCoreWork(.fromFree(1, true))).?.action;
    try std.testing.expectEqual(first, pending.binding.action_id);
    try std.testing.expect(try storage.succeedCoreCall(pending.binding, "Reloaded", .{}));
    const after = try captureCurrent(&storage, &tmp, session.slice(), scratch);
    try std.testing.expectEqual(1, after.actionable_count);
    const next = after.first_action.?;
    try std.testing.expect(first != next);
    try std.testing.expect(try View.actionToolFromCapture(&after, std.testing.io, scratch, next) != null);
    const queued = try View.actionToolFromCapture(&after, std.testing.io, scratch, first);
    try store.testingSubmitMessage(&storage, &tmp, "follow-up", "cancel", session.slice(), "Leave the remaining servers alone.");
    const withdrawn = try captureCurrent(&storage, &tmp, session.slice(), scratch);
    try std.testing.expectEqual(0, withdrawn.actionable_count);
    try std.testing.expectEqual(null, try View.actionToolFromCapture(&withdrawn, std.testing.io, scratch, next));
    try std.testing.expectEqual(null, queued);
}

test "MCP ask approval binds both choices to the saved configuration Action and bypass has no card" {
    const reload = "{ \"operation\" : \"reload\" }";
    for ([_]?protocol.PermissionDecision{ null, .allow_once, .deny }) |choice| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: store.Store = undefined;
        try store.testing.testingSqliteStore(&storage, &tmp, std.testing.io);
        defer storage.close() catch unreachable;
        const session = try mcpSession(&storage, &tmp, if (choice == null) "bypass" else "ask");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try store.settleCallsForTesting(&storage, &tmp, model, "calls", &.{
            .{ .item_id = "list", .name = "list_mcp_servers", .encoded_call_id = "list", .decoded_call_id = "list", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            .{ .item_id = "reload", .name = "configure_mcp_server", .encoded_call_id = "reload", .decoded_call_id = "reload", .encoded_arguments = "{ \\\"operation\\\" : \\\"reload\\\" }", .decoded_arguments = reload },
        });
        try std.testing.expect(try pendingApproval(&storage, &tmp, session.slice(), reload) == null);
        const listing = (try storage.nextCoreWork(.fromFree(1, true))).?.action;
        try std.testing.expectEqual(.list_mcp_servers, listing.tool);
        try std.testing.expect(try storage.succeedCoreCall(listing.binding, "No servers", .{}));
        const pending = try pendingApproval(&storage, &tmp, session.slice(), reload);
        const expected = choice orelse {
            try std.testing.expect(pending == null);
            continue;
        };
        const card = pending orelse return error.MissingApproval;
        try std.testing.expectEqualStrings("\n● Configure an MCP server\n  Tool: configure_mcp_server\n  Arguments:\n  │ " ++ reload ++ "\n", card.text());
        var consent: @import("ActionConsent.zig") = .{};
        consent.apply(.{ .adopt = .{ .action = card.action, .complete = true } });
        try std.testing.expect(consent.draw());
        if (expected == .deny) try std.testing.expectEqual(null, consent.handle(.right, false));
        const decision = consent.handle(.enter, false).?.decision;
        try std.testing.expectEqual(expected, decision.choice);
        var answer: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = decision.action, .decision = decision.choice };
        try answer.key.set("decision");
        try std.testing.expect(storage.decidePermission(&answer, .{}) == .accepted);
        var read: @import("action_read.zig").Read = undefined;
        try storage.readAction(&.{ .session = session, .action_id = card.action }, &read);
        switch (expected) {
            .allow_once => try std.testing.expectEqual(.queued, read.status.pending),
            .deny => try std.testing.expectEqualStrings("denied", read.status.resolved.resolution.code.slice()),
        }
    }
}

test "MCP ask approval uses the frozen server after its Session offer changes" {
    const Store = store.Store;
    const testingStoreToolSet = store.testing.testingStoreToolSet;
    const hostToolRecordsWith = store.testing.hostToolRecordsWith;
    const submitTestMessage = store.testingSubmitMessage;
    const settleCallsForTesting = store.settleCallsForTesting;
    const canonicalCwd = store.testingCanonicalCwd;
    const completeConfiguration = store.testingCompleteConfiguration;
    const tools = tool_defs;
    const records = comptime hostToolRecordsWith(&.{.{
        .name = "fetch_page",
        .owner = .mcp,
        .server = "docs",
        .description = "Fetch a page.",
        .input_schema = "{\"type\":\"object\"}",
    }});
    const digests = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var out: [records.len][32]u8 = undefined;
        for (&records, &out) |*record, *digest| digest.* = tools.recordDigest(record);
        break :blk out;
    };
    const host_tool_set: tools.HostToolSet = .{ .records = &records, .digests = &digests };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try testingStoreToolSet(&storage, &tmp, std.testing.io, &host_tool_set);
    defer storage.close() catch unreachable;
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var command = try completeConfiguration("approval-mcp", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    command.configuration.tools = try .of(&.{"fetch_page"});
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("ask");
    const configured = try storage.configure(&command, .{});
    try std.testing.expect(configured == .accepted);
    const session = configured.accepted.session;
    try submitTestMessage(&storage, &tmp, "approval-input", "approval-input", session.slice(), "fetch");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var update: wire_request.ConfigureCommand = .{};
    try update.key.set("approval-remove");
    update.session = session;
    update.configuration.tools = try .of(&.{"bash"});
    try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
    try settleCallsForTesting(&storage, &tmp, model, "approval-calls", &.{
        .{ .item_id = "item", .name = "fetch_page", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    });
    try std.testing.expect((try storage.configure(&update, .{})).accepted.replayed);
    try update.key.set("approval-busy");
    try std.testing.expect(try storage.configure(&update, .{}) == .busy);
    const card = (try pendingApproval(&storage, &tmp, session.slice(), "{}")).?;
    const action = card.action;
    try std.testing.expect(try card.tool.runner() == .mcp);
    try std.testing.expectEqualStrings("fetch_page", card.tool.name.slice());
    try std.testing.expectEqualStrings("docs", card.tool.server.?.slice());
    try std.testing.expectEqualStrings("\n● fetch_page\n  Tool: fetch_page\n  Server: docs\n  Arguments:\n  │ {}\n", card.text());
    try std.testing.expect((try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })) == null);
    try std.testing.expect(!(try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true })).mcp);
    var allow: protocol.PermissionDecisionCommand = .{ .action_id = action, .decision = .allow_once };
    try allow.key.set("approval-allow");
    allow.session = session;
    try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
    try std.testing.expectEqual(action, (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.mcp.action_id);
    const work = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
    try std.testing.expect(work.mcp and !work.core);
}

test "Current facts traverse every attention row and preserve metadata with fixed scratch" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "current", .{ .read = true });
    defer file.close(io);
    const rendered = try tmp.dir.createFile(io, "rendered", .{ .read = true });
    defer rendered.close(io);
    const reference = "{\"type\":\"text\",\"bytes\":\"13\",\"sha256\":\"" ++ @as([64]u8, @bitCast(@as([32][2]u8, @splat("ab".*)))) ++ "\"}";
    var buffer: [protocol.content_window_bytes]u8 = undefined;
    var output = file.writerStreaming(io, &buffer);
    const writer = &output.interface;
    try writer.writeAll("{\"version\":\"" ++ protocol.wire_version ++ "\",\"type\":\"session_report\",\"delta\":\"full\",\"since\":null,\"profile\":\"current\",\"archive_state\":\"active\",\"session\":{\"reference\":\"k7m2qx\",\"parent\":null,\"workspace\":\"/w\",\"connection\":\"codex\",\"model\":\"m\",\"revision\":\"17\",\"tools\":[\"bash\"],\"loaded_tools\":[\"bash\"],\"app_tools\":[],\"permission_mode\":\"ask\",\"instructions\":{\"type\":\"text\",\"bytes\":\"0\",\"sha256\":\"" ++ @as([64]u8, @splat('0')) ++ "\"},\"output_schema\":null,\"reasoning_effort\":null,\"reasoning_effort_override\":null,\"compaction_trigger\":null,\"output_reservation\":\"0\",\"compaction_trigger_override\":null,\"output_reservation_override\":null,\"label\":null,\"created_at\":\"1\"},\"pending_messages\":\"0\",\"work\":{\"state\":{\"kind\":\"approval\",\"since\":\"1792925300\"},\"turn\":\"7\",\"operation\":\"19\",\"first_action\":\"31\",\"actions\":{\"stop\":false,\"interrupt\":null,\"decide\":null},\"latest_outcome\":null},\"peers\":{\"from_person_at\":null},\"selected_message\":\"k\\n\",\"recent_messages\":[],\"actions\":{\"count\":\"515\",\"unresolved\":[");
    for (0..257) |i| {
        if (i != 0) try writer.writeAll(",");
        try writer.print("{{\"action\":\"{d}\",\"parent_operation\":\"19\",\"call_ordinal\":\"{d}\",\"tool\":\"{s}\",{s}\"permission_revision\":\"23\",\"authorization\":\"pending\",\"call_id\":", .{ i + 31, i, if (i == 0) "fetch_page" else "bash", if (i == 0) "\"server\":\"docs\"," else "" });
        try writer.writeAll(reference ++ ",\"arguments\":" ++ reference ++ ",\"presentation\":{\"line\":{\"before\":\"");
        try writer.writeAll(if (i == 0) &@as([200]u8, @splat('a')) else "Run parser tests");
        try writer.writeAll("\",\"peer\":null,\"after\":null},\"code\":\"pending_permission\",\"sign\":\"needs_you\",\"publication_position\":null}}");
    }
    try writer.writeAll("],\"resolved\":[");
    for (0..257) |i| {
        if (i != 0) try writer.writeAll(",");
        try writer.print("{{\"action\":\"{d}\",\"parent_operation\":\"11\",\"call_ordinal\":\"{d}\",\"code\":\"indeterminate\",\"acceptance_position\":\"{d}\",\"result\":", .{ i + 1001, i, i + 71 });
        try writer.writeAll(reference ++ ",\"presentation\":{\"line\":{\"before\":\"Run parser tests\",\"peer\":null,\"after\":null},\"code\":\"indeterminate\",\"sign\":\"failed\",\"publication_position\":null}}");
    }
    try writer.writeAll("]},\"rejected_calls\":{\"count\":\"257\",\"items\":[");
    for (0..257) |i| {
        if (i != 0) try writer.writeAll(",");
        try writer.print("{{\"parent_operation\":\"11\",\"call_ordinal\":\"{d}\",\"code\":\"unknown_tool\",\"acceptance_position\":\"{d}\",\"result\":", .{ i + 1000, i + 5001 });
        try writer.writeAll(reference ++ ",\"name\":" ++ reference ++ ",\"call_id\":" ++ reference ++ ",\"arguments\":" ++ reference ++ ",\"presentation\":{\"line\":null,\"code\":\"unknown_tool\",\"sign\":\"failed\",\"publication_position\":null}}");
    }
    try writer.writeAll("]},\"actionable_permissions\":[");
    for (0..257) |i| {
        if (i != 0) try writer.writeAll(",");
        try writer.print("{{\"action\":\"{d}\",\"permission_revision\":\"23\"}}", .{i + 31});
    }
    try writer.writeAll("],\"background_actions\":[");
    try writer.print("{{\"action\":\"2001\",\"tool\":\"bash\",\"presentation\":{{\"line\":{{\"before\":\"Run parser tests\",\"peer\":null,\"after\":null}},\"code\":\"background\",\"sign\":\"finished\",\"publication_position\":null}},\"attempted_at\":\"1792925400\",\"background_at\":\"1792925300\",\"values\":\"2\",\"latest_value\":{{\"ordinal\":\"2\",\"published_at\":\"1792925450\",\"text\":{s},\"line\":\"watching\"}}}},", .{reference});
    try writer.writeAll("{\"action\":\"2002\",\"tool\":\"fetch_page\",\"server\":\"docs\",\"presentation\":{\"line\":{\"before\":\"Run parser tests\",\"peer\":null,\"after\":null},\"code\":\"background\",\"sign\":\"finished\",\"publication_position\":null},\"attempted_at\":null,\"background_at\":\"1792925310\",\"values\":\"0\",\"latest_value\":null}");
    try writer.writeAll("],\"execution\":{\"status\":\"partial\",\"dispatch_fenced\":false,\"custody_occupied\":\"3\",\"scratch_used_bytes\":\"987\",\"unavailable\":[\"structured_output\"]}}");
    try output.flush();
    const bytes = try file.length(io);
    const reply = try protocol_reply.CurrentReply.decode(io, file, "k7m2qx", .{ .report = .{ .bytes = bytes } });
    const facts = &reply.current;
    try std.testing.expectEqual(@as(u64, 257), facts.actionable_count);
    try std.testing.expectEqual(@as(u64, 257), facts.indeterminate_count);
    try std.testing.expectEqual(@as(u64, 1001), facts.first_indeterminate.?);
    try std.testing.expect(facts.settings.reasoning_effort == null and facts.settings.reasoning_effort_override == null);
    const Sink = struct {
        counts: [5]usize = @splat(0),
        pub fn visit(self: *@This(), attention: protocol_reply.Current.Attention) !void {
            const kind = @backingInt(attention);
            const i = self.counts[kind];
            switch (attention) {
                .unresolved => |row| {
                    if (i == 0) {
                        try std.testing.expectEqualStrings("fetch_page", row.tool.name().?);
                        try std.testing.expectEqualStrings("docs", row.server.value.?.slice());
                    } else try std.testing.expect(row.server.value == null);
                    try std.testing.expectEqual(@as(u64, 31 + i), row.action.value);
                    try std.testing.expectEqual(@as(u64, 19), row.parent_operation.value);
                    try std.testing.expectEqual(@as(u64, i), row.call_ordinal.value);
                    try std.testing.expectEqual(@as(u64, 13), row.arguments.value.value.text.length);
                    try std.testing.expectEqualStrings(&@as([64]u8, @bitCast(@as([32][2]u8, @splat("ab".*)))), &std.fmt.bytesToHex(row.call_id.value.value.text.digest, .lower));
                    try std.testing.expectEqualStrings(if (i == 0) &@as([200]u8, @splat('a')) else "Run parser tests", row.presentation.value.line.?.words.slice());
                    try std.testing.expectEqual(protocol.ToolPresentation.Code.pending_permission, row.presentation.value.code);
                },
                .resolved => |row| {
                    try std.testing.expectEqual(@as(u64, 1001 + i), row.action.value);
                    try std.testing.expectEqual(@as(u64, 71 + i), row.acceptance_position.value);
                    try std.testing.expectEqualStrings("indeterminate", row.code.slice());
                    try std.testing.expect(row.presentation.value.publication_position == null);
                },
                .rejected => |row| {
                    try std.testing.expectEqual(@as(u64, 1000 + i), row.call_ordinal.value);
                    try std.testing.expectEqual(@as(u64, 5001 + i), row.acceptance_position.value);
                    try std.testing.expectEqualStrings("unknown_tool", row.code.slice());
                    try std.testing.expectEqual(@as(u64, 13), row.name.value.value.text.length);
                    try std.testing.expect(row.presentation.value.line == null);
                },
                .actionable => |row| {
                    try std.testing.expectEqual(@as(u64, 31 + i), row.action.value);
                    try std.testing.expectEqual(@as(u64, 23), row.permission_revision.value);
                },
                .background => |row| {
                    try std.testing.expectEqual(@as(u64, 2001 + i), row.action.value);
                    if (i == 0) {
                        try std.testing.expect(row.server.value == null);
                        try std.testing.expectEqual(@as(u64, 2), row.values.value);
                        try std.testing.expectEqual(@as(u64, 2), row.latest_value.?.ordinal.value);
                        try std.testing.expectEqual(@as(u64, 13), row.latest_value.?.text.value.value.text.length);
                        try std.testing.expectEqualStrings("watching", row.latest_value.?.line.slice());
                    } else {
                        try std.testing.expectEqualStrings("docs", row.server.value.?.slice());
                        try std.testing.expectEqual(@as(u64, 0), row.values.value);
                        try std.testing.expect(row.latest_value == null);
                    }
                },
            }
            self.counts[kind] += 1;
        }
    };
    var sink: Sink = .{};
    try facts.traverse(io, file, &sink);
    try std.testing.expectEqual([5]usize{ 257, 257, 257, 257, 2 }, sink.counts);
    var json = rendered.writerStreaming(io, &buffer);
    try reply.writeJson(io, file, &json.interface);
    try json.flush();
    const roundtrip = try protocol_reply.CurrentReply.decode(io, rendered, "k7m2qx", .{ .report = .{ .bytes = try rendered.length(io) } });
    var again: Sink = .{};
    try roundtrip.current.traverse(io, rendered, &again);
    try std.testing.expectEqual(sink.counts, again.counts);
    const view = @import("session_view.zig");
    const mcp = (try view.actionToolFromCapture(&roundtrip.current, io, rendered, 31)).?;
    try std.testing.expectEqualStrings("fetch_page", mcp.name.slice());
    try std.testing.expectEqualStrings("docs", mcp.server.?.slice());
    try std.testing.expectEqualStrings(&@as([200]u8, @splat('a')), mcp.description.slice());
    const bash = (try view.actionToolFromCapture(&roundtrip.current, io, rendered, 32)).?;
    try std.testing.expectEqualStrings("Run parser tests", bash.description.slice());
    try std.testing.expectEqual(null, try view.actionToolFromCapture(&roundtrip.current, io, rendered, 1001));
    const Failing = struct {
        pub fn visit(_: @This(), _: protocol_reply.Current.Attention) !void {
            return error.SinkFailed;
        }
    };
    try std.testing.expectError(error.SinkFailed, facts.traverse(io, file, Failing{}));
    try std.testing.expectError(error.InvalidObservation, protocol_reply.CurrentReply.decode(io, file, "k7m2qx", .{ .report = .{ .bytes = bytes + 1 } }));
    var prefix: [2048]u8 = undefined;
    try std.testing.expectEqual(prefix.len, try file.readPositionalAll(io, &prefix, 0));
    inline for (.{
        .{ "\"version\":\"" ++ protocol.wire_version ++ "\"", "\"version\":\"" ++ protocol.other_wire_version ++ "\"" },
        .{ "\"tools\":[\"bash\"]", "\"tools\":[\"ba.h\"]" },
        .{ "\"tool\":\"bash\"", "\"tool\":\"ba.h\"" },
        .{ "\"loaded_tools\":[\"bash\"]", "\"loaded_tools\":[\"ba.h\"]" },
        .{ "\"turn\":\"7\"", "\"turn\":\"0\"" },
        .{ "\"operation\":\"19\"", "\"operation\":\"00\"" },
        .{ "\"selected_message\"", "\"ignored__message\"" },
        .{ "\"type\":\"text\"", "\"meta\":\"text\"" },
        .{ &@as([64]u8, @bitCast(@as([32][2]u8, @splat("ab".*)))), &@as([64]u8, @bitCast(@as([32][2]u8, @splat("xz".*)))) },
    }) |case| {
        const offset = std.mem.indexOf(u8, &prefix, case[0]).?;
        try file.writePositionalAll(io, case[1], offset);
        try std.testing.expectError(error.InvalidObservation, protocol_reply.CurrentReply.decode(io, file, "k7m2qx", .{ .report = .{ .bytes = bytes } }));
        try file.writePositionalAll(io, case[0], offset);
    }
    try std.testing.expectEqual(bytes, try file.length(io));
    std.debug.print("Current facts={d}B, fixed scanner/token/input=16384B, capture={d}B; 4x257 rows, no population allocation\n", .{ @sizeOf(protocol_reply.Current), bytes });
}

test "SUI-61 Action-sourced inputs draw nothing in the conversation" {
    const View = @import("session_view.zig");
    const Sink = struct {
        pub fn feed(_: *@This(), _: []const u8) !void {
            return error.UnexpectedOutput;
        }
        pub fn excluding(_: *@This(), _: u64) void {}
    };
    var sink: Sink = .{};
    const content_ref: @FieldType(protocol.ActivityItem.Message, "content") = .{ .value = .{ .text = .{ .length = 5, .digest = @splat(0) } } };
    for (std.enums.values(@FieldType(protocol.ActivityItem.Message, "state"))) |state| {
        const value: protocol.ActivityItem.Message = .{
            .admission = 1,
            .key = .{},
            .turn = null,
            .state = state,
            .content = content_ref,
            .admitted_at = 1,
            .origin = .{ .action = 42 },
        };
        for ([_]protocol.ActivityItem.Value{ .{ .received = value }, .{ .user = value }, .{ .admission = value } }) |row| {
            const item: protocol.ActivityItem = .{ .position = 1, .at = 1, .value = row };
            try std.testing.expect(!try View.render(undefined, "unused", "k7m2qx", undefined, null, item, false, &sink, false, "", .{ .viewport = .wcwidth }, .none, false));
        }
    }
}
