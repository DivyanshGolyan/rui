const std = @import("std");
const execution_owner = @import("execution_owner.zig");
const store = @import("store.zig");
const protocol = @import("protocol.zig");
const wire_request = @import("wire_request.zig");
const tools = @import("tools.zig");
const execution = @import("execution.zig");
const mcp = @import("server_mcp.zig");
const tool_result = @import("tool_result.zig");
const action_attempt = @import("action_attempt.zig");
const Script = @import("mcp/test_server.zig");
const Fixture = if (@import("builtin").is_test) @import("server_host_testing.zig").Fixture else void;
const poll = @import("test_poll");

const records = blk: {
    var out = tools.built_in_tool_set.records[0..tools.built_in_tool_set.records.len].* ++ [_]tools.Record{
        .{ .name = "fetch_other", .owner = .mcp, .server = "other", .description = "Fetch elsewhere.", .input_schema = "{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}" },
        .{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a page.", .input_schema = "{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}" },
    };
    std.mem.sort(tools.Record, &out, {}, struct {
        fn lessThan(_: void, a: tools.Record, b: tools.Record) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
    break :blk out;
};
const digests = blk: {
    @setEvalBranchQuota(1_000_000);
    var out: [records.len][32]u8 = undefined;
    for (&records, &out) |*record, *digest| digest.* = tools.recordDigest(record);
    break :blk out;
};
const host_tool_set: tools.HostToolSet = .{ .records = &records, .digests = &digests };
const reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"page payload\"}]}}");
const arguments = "{\"q\":\"first\",\"rui_call_description\":\"Read docs\",\"unlisted\":\"for the server to judge\"}";
const second_arguments = "{\"q\":\"second\",\"rui_call_description\":\"Read next\"}";
const image_png = @embedFile("codecs/fixtures/image-input/pixel.png");
const image_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==";
const media = @import("input_media.zig");
const image_reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"before\"}," ++
    "{\"type\":\"image\",\"data\":\"" ++ image_b64 ++ "\",\"mimeType\":\"IMAGE/PNG\"}," ++
    "{\"type\":\"image\",\"data\":\"" ++ media.fixtureBase64(media.webp_fixture) ++ "\",\"mimeType\":\"image\\/WeB\\u0050\"}," ++
    "{\"type\":\"image\",\"data\":\"" ++ media.fixtureBase64(media.gif_fixture) ++ "\",\"mimeType\":\"Image/GIF\"}," ++
    "{\"type\":\"text\",\"text\":\"after\"}]}}");
const bad_image_reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"image\",\"data\":\"not-base64-secret\",\"mimeType\":\"image/png\"}]}}");
const Case = enum { success, image, image_bad, image_exhausted, image_stop_race, retention_saved, retention_refused, retention_tight, retention_no_bash, retention_settlement_failure, retention_settlement_unlink_failure, two_calls, timeout, down, stop, stop_unsent, shutdown, interrupted_input, concurrent };

const TestParts = if (@import("builtin").is_test) @import("server_host_testing.zig").TestParts else void;

test "Host MCP forwards the model's arguments and metadata into a historical continuation" {
    try run(.success);
}

test "Host MCP settles image parts on the original call" {
    try run(.image);
}

test "Host MCP malformed image settles canonical text without base64" {
    try run(.image_bad);
}

test "Host MCP image scratch exhaustion settles storage failure without fencing" {
    try run(.image_exhausted);
}

test "Host MCP definite image settlement survives an earlier Session stop" {
    try run(.image_stop_race);
}

test "Host MCP retains sanitized full image output only when Bash is offered" {
    try run(.retention_saved);
    try run(.retention_refused);
    try run(.retention_tight);
    try run(.retention_no_bash);
}

test "Host MCP releases a retained result when settlement fails" {
    try run(.retention_settlement_failure);
    try run(.retention_settlement_unlink_failure);
}

test "Host MCP offers the second call of one model reply while the first runs" {
    try run(.two_calls);
}

test "Host MCP timeout closes a sent request and records outcome unknown" {
    try run(.timeout);
}

test "Host MCP unavailable server records failed not run and continues" {
    try run(.down);
}

test "Host MCP Session stop after send preserves indeterminate through Action settlement" {
    try run(.stop);
    try run(.stop_unsent);
}

test "Host MCP shutdown closes sent socket and recovery records indeterminate without retry" {
    try run(.shutdown);
}

test "Host MCP teardown preserves an early error and releases custody without sending the request" {
    try run(.interrupted_input);
}

fn failAfterInput(drive: mcp.TestDrive) !void {
    defer drive.deinit();
    _ = try drive.admit();
    _ = try drive.wait(.mcp_input);
    return error.InjectedFailure;
}

test "Host MCP independent Sessions progress while another Session holds a reply" {
    try run(.concurrent);
}

fn run(case: Case) !void {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage = try allocator.create(store.Store);
    defer allocator.destroy(storage);
    try store.testingStoreWith(&.{ .engine = .sqlite }, storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
    var storage_open = true;
    defer if (storage_open) storage.close() catch unreachable;
    const workspace_buffer = try allocator.create([protocol.max_workspace_bytes]u8);
    defer allocator.destroy(workspace_buffer);
    const workspace = try store.testingCanonicalCwd(std.testing.io, workspace_buffer);
    const command = try allocator.create(wire_request.ConfigureCommand);
    defer allocator.destroy(command);
    command.* = try store.testingCompleteConfiguration("mcp-config", "", workspace, "model-a");
    const retention_case = case == .retention_saved or case == .retention_refused or case == .retention_tight or case == .retention_no_bash or case == .retention_settlement_failure or case == .retention_settlement_unlink_failure;
    command.configuration.tools = try .of(if (case == .retention_saved or case == .retention_refused or case == .retention_tight or case == .retention_settlement_failure or case == .retention_settlement_unlink_failure) &.{ "bash", "fetch_page" } else &.{"fetch_page"});
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("bypass");
    const configured = try storage.configure(command, .{});
    try expectHere(@src(), configured == .accepted);
    const session = configured.accepted.session;
    try store.testingSubmitMessage(storage, &tmp, "mcp-message", "mcp-message", session.slice(), "fetch");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const calls = [_]store.TestingCall{
        .{ .item_id = "item-1", .name = "fetch_page", .encoded_call_id = "call-1", .decoded_call_id = "call-1", .encoded_arguments = "{\\\"q\\\":\\\"first\\\",\\\"rui_call_description\\\":\\\"Read docs\\\",\\\"unlisted\\\":\\\"for the server to judge\\\"}", .decoded_arguments = arguments },
        .{ .item_id = "item-2", .name = "fetch_page", .encoded_call_id = "call-2", .decoded_call_id = "call-2", .encoded_arguments = "{\\\"q\\\":\\\"second\\\",\\\"rui_call_description\\\":\\\"Read next\\\"}", .decoded_arguments = second_arguments },
    };
    const count: usize = if (case == .two_calls) 2 else 1;
    try store.settleCallsForTesting(storage, &tmp, binding, "mcp-calls", calls[0..count]);
    try expectHere(@src(), (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
    try expectHere(@src(), (try storage.admitNextModelAttempt(.{})) == null);

    const other = if (case == .concurrent) blk: {
        try command.key.set("other-config");
        command.configuration.tools = try .of(&.{"fetch_other"});
        const other_configured = try storage.configure(command, .{});
        try expectHere(@src(), other_configured == .accepted);
        const other_session = other_configured.accepted.session;
        try expectHere(@src(), !std.mem.eql(u8, session.slice(), other_session.slice()));
        try store.testingSubmitMessage(storage, &tmp, "other-message", "other-message", other_session.slice(), "fetch other");
        const other_binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        var other_call = calls[0];
        other_call.name = "fetch_other";
        try store.settleCallsForTesting(storage, &tmp, other_binding, "other-calls", &.{other_call});
        break :blk other_binding;
    } else null;

    const long_text = try allocator.alloc(u8, @import("mcp/result_text.zig").excerpt_bytes + 37);
    defer allocator.free(long_text);
    @memset(long_text, 'x');
    const retention_body = try std.fmt.allocPrint(allocator, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"start\"}},{{\"type\":\"image\",\"data\":\"not-base64-secret\",\"mimeType\":\"image/png\"}},{{\"type\":\"image\",\"data\":\"{s}\",\"mimeType\":\"image/png\"}},{{\"type\":\"text\",\"text\":\"{s}END-OF-TEXT\"}}]}}}}", .{ image_b64, long_text });
    defer allocator.free(retention_body);
    const retention_reply = try std.fmt.allocPrint(allocator, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}", .{ retention_body.len, retention_body });
    defer allocator.free(retention_reply);
    const script = try allocator.create(Script);
    defer allocator.destroy(script);
    script.* = .{
        .reply = if (retention_case) retention_reply else if (case == .image_bad) bad_image_reply else if (case == .image or case == .image_exhausted or case == .image_stop_race) image_reply else reply,
        .more = if (case == .two_calls) &.{reply} else &.{},
        .gate_request = if (case == .two_calls or case == .image_stop_race) 1 else 0,
        .hold_reply = case == .timeout or case == .stop or case == .shutdown or case == .concurrent,
    };
    if (case != .down) try script.start();
    defer if (case != .down) script.stop();
    if (case == .down) script.port = try @import("socket_fixture.zig").refusedPort();
    var url_buffer: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/mcp", .{script.port});
    const other_script = try allocator.create(Script);
    defer allocator.destroy(other_script);
    other_script.* = .{ .reply = reply };
    if (case == .concurrent) try other_script.start();
    defer if (case == .concurrent) other_script.stop();
    var other_url_buffer: [128]u8 = undefined;
    const other_url = try std.fmt.bufPrint(&other_url_buffer, "http://127.0.0.1:{d}/mcp", .{if (case == .concurrent) other_script.port else @as(u16, 1)});
    const timeout_ms: u64 = switch (case) {
        .down => 50,
        .success => @import("server_mcp_settings.zig").default_timeout_ms,
        else => 5_000,
    };
    var servers = [_]mcp.Server{
        try mcp.Server.testingHttp(&mcp_client, "docs", url, "secret", timeout_ms),
        try mcp.Server.testingHttp(&mcp_client, "other", other_url, "other-secret", 5_000),
    };
    const retention = @import("output_retention.zig");
    const root_buffer = try allocator.create([protocol.max_store_bytes]u8);
    defer allocator.destroy(root_buffer);
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    var retained: [2]retention.Entry = @splat(.{});
    var remove_gate: std.atomic.Value(bool) = .init(case == .retention_settlement_unlink_failure);
    var queue = retention.Queue.initializeWithRemoval(std.testing.io, root, .{ .used = &used, .limit = if (case == .image_exhausted) 0 else if (case == .retention_tight) 16 * 1024 else 8 * 1024 * 1024 }, retained[0..(if (case == .retention_refused) 0 else retained.len)], .{ .gated = &remove_gate });
    defer {
        remove_gate.store(false, .release);
        queue.cleanupAll();
    }
    var custody: [2]execution.CustodyRecord = @splat(.{});
    const host = try allocator.create(Fixture);
    defer allocator.destroy(host);
    host.* = .{ .io = std.testing.io, .allocator = allocator, .lease = undefined, .store = storage, .mcp_servers = .{ .servers = &servers }, .retention = &queue };
    var host_parts: TestParts = undefined;
    host_parts.attach(host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    host.lifecycle.store_gate = storage.launchGate();
    execution_state.init(custody[0..(if (case == .concurrent or case == .two_calls) 2 else 1)], null, &host_parts.lifecycle, &host.scratch_used, null);
    const parts: action_attempt.Parts = .{ .store = storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 };
    const results: tool_result.Results = .{ .allocator = host.allocator, .io = host.io, .retention = host.retention };
    const settlement_failure = case == .retention_settlement_failure or case == .retention_settlement_unlink_failure;
    if (settlement_failure) host.probes.arm(.result_before_commit);
    var action_binding: store.ActionAttemptBinding = undefined;
    {
        var home: mcp.Home = .{};
        const drive = try mcp.TestDrive.attach(&home, parts, results, host.mcp_servers, session.slice());
        if (case == .interrupted_input) {
            try std.testing.expectError(error.InjectedFailure, failAfterInput(drive));
            try std.testing.expectEqual(0, parts.custody.occupied());
            try std.testing.expectEqual(0, servers[0].pins);
            try std.testing.expectEqual(0, script.requests.load(.acquire));
            return;
        }
        defer drive.deinit();
        for (0..count) |ordinal| {
            const selected = try drive.admit();
            try std.testing.expectEqual(binding.session, selected.session);
            _ = try drive.wait(.mcp_input);
            try std.testing.expectEqual(servers[0].timeout_ms, home.input.timeout_ms);
            if (ordinal == 0) action_binding = home.input.binding else try std.testing.expectEqual(action_binding.action_id + 1, selected.action_id);
            _ = try drive.wait(.hosted_check);
            try std.testing.expectEqual(ordinal + 1, try home.calls.checkCustody(parts.custody));
            const first_held = case == .two_calls and ordinal == 0;
            if (first_held or case == .image_stop_race or script.hold_reply) try drive.waitForRequest(script);
            switch (case) {
                .image_stop_race => {
                    try drive.receiveBeforeStop(script);
                    try drive.stopSession(session.slice());
                    try drive.revokeStopped();
                },
                .concurrent => {
                    const second = try drive.admit();
                    try std.testing.expectEqual(other.?.session, second.session);
                    try std.testing.expect(second.action_id != selected.action_id);
                    _ = try drive.wait(.action);
                    try std.testing.expect(!home.contains(second.action_id) and home.contains(selected.action_id));
                    try std.testing.expect(!script.connection_closed.load(.acquire));
                    try std.testing.expectEqual(1, try home.calls.checkCustody(parts.custody));
                },
                .stop, .stop_unsent => {
                    try drive.stopSession(session.slice());
                    try drive.revokeStopped();
                },
                .timeout => home.calls.entries.items[0].running.?.deadline_ms = 0,
                else => {},
            }
            if (case == .concurrent or case == .shutdown) {
                _ = host.lifecycle.advance(.stopping);
            } else if (settlement_failure) {
                try std.testing.expectError(error.InjectedCommitFailure, drive.wait(.action));
                try std.testing.expect(!host.lifecycle.launchAllowed());
            } else if (!first_held) {
                const saved = try (try drive.wait(.action)).action.result;
                if (case == .image_stop_race) try std.testing.expectEqual(store.ActionSettlement.Outcome.session_stop, saved.outcome);
                if (case == .two_calls) {
                    try std.testing.expect(home.contains(action_binding.action_id) and !home.contains(selected.action_id));
                    try std.testing.expect(try store.testing.pickHomeTool(drive.unit) == null);
                    try std.testing.expect(!drive.unit.lane.surveyedWork(false, .fromFree(1, true)).tool_continuation);
                    try std.testing.expect(script.releaseGated(reply));
                    _ = try drive.wait(.action);
                }
                try std.testing.expect(!home.busy());
            }
            if (case == .down or case == .stop_unsent) continue;
            try std.testing.expectEqual(ordinal + 1, script.requests.load(.acquire));
            const seen = script.seen[0..script.seen_len];
            const body_start = (std.mem.indexOf(u8, seen, "\r\n\r\n") orelse return error.MissingHttpBody) + 4;
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, seen[body_start..], .{});
            defer parsed.deinit();
            const body = parsed.value.object;
            try std.testing.expectEqual(@as(i64, 1), body.get("id").?.integer);
            try std.testing.expectEqualStrings("tools/call", body.get("method").?.string);
            const params = body.get("params").?.object;
            const args = params.get("arguments").?.object;
            try std.testing.expectEqual(@as(usize, if (ordinal == 0) 2 else 1), args.count());
            if (ordinal == 0) try std.testing.expectEqualStrings("for the server to judge", args.get("unlisted").?.string);
            try std.testing.expectEqualStrings(if (ordinal == 0) "first" else "second", args.get("q").?.string);
            const meta = params.get("_meta").?.object;
            try std.testing.expectEqual(@as(usize, 6), meta.count());
            try expectHere(@src(), meta.get("dev.rui/parentSessionId") == null);
            try std.testing.expectEqualStrings(session.slice(), meta.get("dev.rui/sessionId").?.string);
            try std.testing.expectEqualStrings(session.slice(), meta.get("dev.rui/rootSessionId").?.string);
            var turn_buffer: [32]u8 = undefined;
            const turn = try std.fmt.bufPrint(&turn_buffer, "{d}", .{binding.turn_id});
            try std.testing.expectEqualStrings(turn, meta.get("dev.rui/turnId").?.string);
        }
    }
    for (&servers) |*server| try std.testing.expectEqual(0, server.pins);
    if (case == .image_stop_race) {
        try std.testing.expectEqual(0, parts.custody.occupied());
        try std.testing.expectEqual(@as(u64, 1), try store.testing.sqlite_only.queryU64(storage, "SELECT count(*) FROM action_operation WHERE resolution_code='succeeded'", .{}));
        try std.testing.expectEqual(@as(u64, 1), try store.testing.sqlite_only.queryU64(storage, "SELECT count(*) FROM content WHERE digest=?1 AND byte_length=?2", .{ store.testing.Blob{ .bytes = &protocol.contentDigest(image_png) }, image_png.len }));
        return;
    }
    if (other) |second| {
        const other_report = try store.testingSessionReportWithProfile(storage, &tmp, &second.session, 1024 * 1024, .full);
        defer allocator.free(other_report);
        try expectHere(@src(), std.mem.indexOf(u8, other_report, "page payload") != null);
        const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try std.testing.expectEqual(second.turn_id, next.turn_id);
    }
    if (case == .shutdown or case == .concurrent) {
        try store.testing.recoverOnRestart(storage);
        try std.testing.expectEqual(1, try store.testing.sqlite_only.queryU64(storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND attempt_ordinal=1 AND resolution_code='indeterminate'", .{action_binding.action_id}));
        try expectHere(@src(), (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })) == null);
    }
    if (case == .timeout or case == .stop or case == .shutdown or case == .concurrent) {
        try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(5)), &script.connection_closed, poll.isSet);
    }
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
    if (settlement_failure) {
        try std.testing.expect(storage.isFenced());
        try std.testing.expect(!host.lifecycle.launchAllowed());
        var filename_buffer: [128]u8 = undefined;
        const filename = try std.fmt.bufPrint(&filename_buffer, "mcp-output-{d}-1.tmp", .{try store.testing.sqlite_only.queryU64(storage, "SELECT action_id FROM action_operation", .{})});
        if (case == .retention_settlement_unlink_failure) {
            const stat = try tmp.dir.statFile(std.testing.io, filename, .{});
            try std.testing.expect(stat.size > 0);
            try std.testing.expectEqual(stat.size, used.load(.acquire));
            try std.testing.expectEqual(@as(usize, 1), queue.occupied());
            remove_gate.store(false, .release);
            queue.cleanupAll();
        }
        try std.testing.expectEqual(@as(usize, 0), queue.occupied());
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, filename, .{}));
        storage_open = false;
        try storage.close();
        try store.testingStoreWith(&.{ .engine = .sqlite }, storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
        storage_open = true;
        try store.testing.recoverOnRestart(storage);
        try std.testing.expectEqual(@as(u64, 1), try store.testing.sqlite_only.queryU64(storage, "SELECT count(*) FROM action_operation WHERE resolution_code='indeterminate'", .{}));
        return;
    }
    if (retention_case) {
        try std.testing.expect(host.lifecycle.launchAllowed());
        try std.testing.expect(!storage.isFenced());
        try std.testing.expectEqual(@as(u64, 1), try store.testing.sqlite_only.queryU64(storage, "SELECT count(*) FROM action_operation WHERE resolution_code='succeeded'", .{}));
        try std.testing.expectEqual(@as(usize, @intFromBool(case == .retention_saved)), queue.occupied());
        var path_buffer: [128]u8 = undefined;
        const filename = try std.fmt.bufPrint(&path_buffer, "mcp-output-{d}-1.tmp", .{(try store.testing.sqlite_only.queryU64(storage, "SELECT action_id FROM action_operation", .{}))});
        if (case == .retention_saved) {
            const contents = try tmp.dir.readFileAlloc(std.testing.io, filename, allocator, .limited(1024 * 1024));
            defer allocator.free(contents);
            try std.testing.expect(std.mem.indexOf(u8, contents, long_text) != null);
            try std.testing.expect(std.mem.indexOf(u8, contents, "END-OF-TEXT") != null);
            try std.testing.expect(std.mem.indexOf(u8, contents, "[Image unavailable: invalid base64]") != null);
            try std.testing.expect(std.mem.indexOf(u8, contents, "[Image]") != null);
            try std.testing.expect(std.mem.indexOf(u8, contents, image_b64) == null);
            try std.testing.expect(std.mem.indexOf(u8, contents, "not-base64-secret") == null);
        } else {
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, filename, .{}));
        }
        const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        try expectNextRequest(storage, &tmp, continuation, "", 1, true, case);
        return;
    }
    if (case == .timeout or case == .down or case == .stop or case == .stop_unsent or case == .image_exhausted or case == .success) {
        const api = @import("diagnostic_read.zig");
        var request: api.Request = .{};
        try request.session.set(session.slice());
        var page: api.Page = undefined;
        try storage.readDiagnostics(&request, &page);
        try std.testing.expectEqual(@as(u8, @intFromBool(case != .success)), page.count);
        if (case != .success) {
            const row = page.rows[0];
            try std.testing.expectEqual(.attempted, row.subject.action.edge);
            try std.testing.expectEqual(1, row.subject.action.occurrence);
            const evidence = row.evidence.?;
            switch (case) {
                .timeout => {
                    try std.testing.expectEqual(.timeout, evidence.primary.cause.transport);
                    try std.testing.expectEqual(.possible, evidence.primary.effect);
                },
                .down, .stop_unsent => try std.testing.expectEqual(.excluded, evidence.primary.effect),
                .stop => try std.testing.expectEqual(.possible, evidence.primary.effect),
                .image_exhausted => {
                    try std.testing.expectEqual(.answered, evidence.primary.effect);
                    try std.testing.expectEqual(.capacity, evidence.primary.cause.storage);
                    try std.testing.expectEqual(.failed, evidence.capture);
                },
                else => unreachable,
            }
        }
    }
    if (case == .image or case == .image_bad or case == .image_exhausted) {
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
        try std.testing.expect(host.lifecycle.launchAllowed());
        try std.testing.expect(!storage.isFenced());
        const sql = store.testing.sqlite_only;
        if (case == .image_exhausted) try store.testing.recoverOnRestart(storage);
        const code = if (case == .image_exhausted) "storage_failed" else "succeeded";
        try std.testing.expectEqual(@as(u64, 1), try sql.queryU64(storage, "SELECT count(*) FROM action_operation WHERE resolution_code=?1", .{code}));
        if (case == .image) {
            try std.testing.expectEqual(@as(u64, 1), try sql.queryU64(storage, "SELECT count(*) FROM content WHERE digest=?1 AND byte_length=?2", .{ store.testing.Blob{ .bytes = &protocol.contentDigest(image_png) }, image_png.len }));
            try std.testing.expectEqual(@as(u64, 1), try sql.queryU64(storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE c.form=1", .{}));
        }
        if (case == .image_exhausted) {
            const text = @import("result_fault.zig").storage_failed_text;
            try std.testing.expectEqualStrings("The Host's scratch storage filled while saving this result.", text);
            try std.testing.expectEqual(@as(u64, 1), try sql.queryU64(storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='storage_failed' AND c.form=0 AND c.byte_length=?2 AND c.digest=?3", .{ action_binding.action_id, text.len, store.testing.Blob{ .bytes = &protocol.contentDigest(text) } }));
        }
        if (case == .image_bad) {
            try std.testing.expectEqual(@as(u64, 1), try sql.queryU64(storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE c.form=0", .{}));
            const report = try store.testingSessionReportWithProfile(storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer allocator.free(report);
            try std.testing.expect(std.mem.indexOf(u8, report, "not-base64-secret") == null);
            try std.testing.expect(std.mem.indexOf(u8, report, "invalid base64") != null);
        }
        if (case == .image) {
            try std.testing.expectError(error.StaleActionAttemptBinding, settleImageParts(storage, &tmp, action_binding));
            try std.testing.expect(!storage.isFenced());
        }
        if (case == .image) {
            storage_open = false;
            try storage.close();
            try store.testingStoreWith(&.{ .engine = .sqlite }, storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
            storage_open = true;
        }
        try std.testing.expect((try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })) == null);
        if (case == .image) {
            const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(binding.turn_id, continuation.turn_id);
            try expectNextRequest(storage, &tmp, continuation, "", 1, true, null);
        }
        return;
    }
    const expected = switch (case) {
        .success, .two_calls => "page payload",
        .image, .image_bad, .image_exhausted, .image_stop_race, .retention_saved, .retention_refused, .retention_tight, .retention_no_bash, .retention_settlement_failure, .retention_settlement_unlink_failure, .interrupted_input => unreachable,
        .timeout => "Outcome unknown",
        .stop => "Outcome unknown: Session stop closed the connection after the MCP request was sent. The call may or may not have run; it was not retried.",
        .stop_unsent => "Cancelled by Session stop. Failed, not run: the MCP request was not sent.",
        .shutdown, .concurrent => "Outcome unknown",
        .down => "Failed, not run",
    };
    const report = try store.testingSessionReportWithProfile(storage, &tmp, session.slice(), 1024 * 1024, .full);
    defer allocator.free(report);
    try expectHere(@src(), std.mem.indexOf(u8, report, expected) != null);
    if (case == .stop or case == .stop_unsent) {
        var read: @import("action_read.zig").Read = undefined;
        try storage.readAction(&.{ .session = try .from(session.slice()), .action_id = action_binding.action_id }, &read);
        try std.testing.expectEqualStrings(expected, read.status.resolved.window.text.slice());
        const indeterminate_count = try store.testing.sqlite_only.queryU64(storage, "SELECT count(*) FROM action_operation WHERE resolution_code='indeterminate'", .{});
        try std.testing.expectEqual(@as(u64, if (case == .stop) 1 else 0), indeterminate_count);
        const cancelled_count = try store.testing.sqlite_only.queryU64(storage, "SELECT count(*) FROM action_operation WHERE resolution_code='cancelled'", .{});
        try std.testing.expectEqual(@as(u64, if (case == .stop_unsent) 1 else 0), cancelled_count);
        if (case == .stop_unsent) try std.testing.expect(!script.request_received.load(.acquire));
        try expectHere(@src(), (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })) == null);
        return;
    }
    const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try std.testing.expectEqual(binding.turn_id, continuation.turn_id);
    const view = try allocator.create(store.testing.TestingPage);
    defer allocator.destroy(view);
    view.open(storage, continuation);
    defer if (view.isActive()) view.close();
    var position: u64 = 0;
    var found: usize = 0;
    while (try view.nextEntry(position)) |entry| {
        position = entry.position;
        if (entry.kind != .tool_results) continue;
        while (try view.nextToolResult()) |result| {
            var reader: store.testing.TestingReader = undefined;
            try view.openContent(result.output.?, &reader);
            defer reader.close();
            const bytes = try allocator.alloc(u8, @intCast(result.output.?.length));
            defer allocator.free(bytes);
            try std.testing.expectEqual(bytes.len, try reader.read(0, bytes));
            try expectHere(@src(), std.mem.indexOf(u8, bytes, expected) != null);
            found += 1;
        }
    }
    try std.testing.expectEqual(count, found);
    view.close();
    try expectNextRequest(storage, &tmp, continuation, expected, count, false, null);
}

const task_created = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"task\",\"taskId\":\"t-1\",\"status\":\"working\",\"ttlMs\":600000,\"pollIntervalMs\":60000}}");
const task_short = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"task\",\"taskId\":\"t-1\",\"status\":\"working\",\"ttlMs\":5000,\"pollIntervalMs\":60000}}");
const task_done = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"complete\",\"taskId\":\"t-1\",\"status\":\"completed\",\"ttlMs\":600000,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"task payload\"}]}}}");
const task_asks = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"resultType\":\"complete\",\"taskId\":\"t-1\",\"status\":\"input_required\",\"ttlMs\":600000}}");
const task_proxy_error = "HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/html\r\nContent-Length: 9\r\n\r\n<h1>503\n";
const task_cancelled = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}");
const TaskCase = enum { completed, live_remove, unreadable_poll, restart, replaced, readded, stop, stop_poll, expire_poll, expire_live, expire_restored, question, server_gone };

test "live MCP removal keeps an admitted call and its later task on the retiring server" {
    try runTask(.live_remove);
}

test "Host MCP task the server holds is polled until its result settles the call once" {
    try runTask(.completed);
}

test "Host MCP task outlives a poll answered without the task's state" {
    try runTask(.unreadable_poll);
}

test "Host MCP task survives a Host restart and is polled from the Store" {
    try runTask(.restart);
}

test "live MCP recovery never polls a replacement under the same name" {
    try runTask(.replaced);
    try runTask(.readded);
}

test "Host MCP Session stop settles a held task and asks the server to cancel it" {
    try runTask(.stop);
}

test "Host MCP task releases an outstanding poll on Session stop or task expiry" {
    try runTask(.stop_poll);
    try runTask(.expire_poll);
}

test "Host MCP task expires at the committed deadline after a delayed acknowledgement with or without restart" {
    try runTask(.expire_restored);
    try runTask(.expire_live);
}

test "Host MCP task that asks a question settles outcome unknown and is cancelled" {
    try runTask(.question);
}

test "Host MCP task whose server is no longer configured settles outcome unknown" {
    try runTask(.server_gone);
}

test "Host MCP task handoff, recovery and cancellation on MySQL" {
    for (std.enums.values(TaskCase)) |case| {
        runTaskOn(case, .mysql) catch |err| {
            if (err == error.MysqlRequired) return error.SkipZigTest;
            std.debug.print("MCP task case {s} failed on MySQL\n", .{@tagName(case)});
            return err;
        };
    }
}

fn runTask(case: TaskCase) !void {
    try runTaskOn(case, .sqlite);
}

fn taskTime(comptime ms: u64) @TypeOf(std.testing.io.vtable.now) {
    return struct {
        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock != .real) return std.testing.io.vtable.now(userdata, clock);
            return .fromNanoseconds(ms * std.time.ns_per_ms);
        }
    }.now;
}

const TaskDrive = struct {
    run: mcp.TestDrive,
    script: *const Script,
    delayed_ack: ?*std.Io.VTable = null,

    fn wait(self: @This(), comptime until: enum { admitted, held, polling, settled, drained }) !void {
        try poll.waitUntil(std.testing.io, poll.after(std.testing.io, .fromSeconds(10)), self, struct {
            fn step(d: TaskDrive) !bool {
                for (d.run.home.calls.tasks.held.values()) |entry| {
                    if (entry.want == .poll and entry.request == null) entry.due_ms = 0;
                }
                const answer = try d.run.next();
                if (answer) |done| {
                    if (done == .mcp_hand) {
                        if (d.delayed_ack) |clock| clock.now = taskTime(101_000);
                    }
                    try d.run.finish(done);
                }
                return switch (until) {
                    .admitted => d.run.home.calls.any(),
                    .held => d.run.home.heldTasks() == 1 and !d.run.home.calls.any(),
                    .polling => d.script.requests.load(.acquire) == 2,
                    .settled => answer != null and answer.? == .action,
                    .drained => d.run.unit.idle() and !d.run.home.busy(),
                };
            }
        }.step);
    }
};

fn runTaskOn(case: TaskCase, engine: store.testing.Engine) !void {
    var mcp_client: @import("mcp/Transport.zig") = undefined;
    try mcp_client.init(std.testing.allocator, std.testing.io, .{});
    defer mcp_client.deinit();
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const storage = try allocator.create(store.Store);
    defer allocator.destroy(storage);
    const delayed = case == .expire_live or case == .expire_restored;
    var clock = std.testing.io.vtable.*;
    if (delayed) clock.now = taskTime(100_999);
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &clock };
    const options: store.testing.TestingStoreOptions = .{ .host_tool_set = &host_tool_set, .lanes = store.hostLanes(engine == .mysql) };
    try store.testingStoreWith(&.{ .engine = engine }, storage, &tmp, io, options);
    var storage_open = true;
    defer if (storage_open) storage.close() catch unreachable;
    const workspace_buffer = try allocator.create([protocol.max_workspace_bytes]u8);
    defer allocator.destroy(workspace_buffer);
    const workspace = try store.testingCanonicalCwd(std.testing.io, workspace_buffer);
    const command = try allocator.create(wire_request.ConfigureCommand);
    defer allocator.destroy(command);
    command.* = try store.testingCompleteConfiguration("mcp-config", "", workspace, "model-a");
    if (options.lanes > 1) {
        const lane: u8 = if (case == .live_remove) 0 else 1;
        command.session = try store.testing.configureTestSessionHomedOn(storage, lane, options.lanes, "mcp-task");
    }
    command.configuration.tools = try .of(&.{"fetch_page"});
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("bypass");
    const configured = try storage.configure(command, .{});
    try expectHere(@src(), configured == .accepted);
    const session = configured.accepted.session;
    try store.testingSubmitMessage(storage, &tmp, "mcp-message", "mcp-message", session.slice(), "fetch");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try store.settleCallsForTesting(storage, &tmp, binding, "mcp-calls", &.{.{ .item_id = "item-1", .name = "fetch_page", .encoded_call_id = "call-1", .decoded_call_id = "call-1", .encoded_arguments = "{\\\"q\\\":\\\"second\\\",\\\"rui_call_description\\\":\\\"Read next\\\"}", .decoded_arguments = second_arguments }});

    const script = try allocator.create(Script);
    defer allocator.destroy(script);
    script.* = .{ .reply = if (delayed) task_short else task_created, .gate_request = if (case == .stop_poll or case == .expire_poll) 2 else 0, .more = switch (case) {
        .completed, .live_remove, .restart => &.{task_done},
        .unreadable_poll => &.{ task_proxy_error, task_done },
        .stop => &.{task_cancelled},
        .stop_poll => &.{ task_done, task_cancelled },
        .expire_poll => &.{task_done},
        .question => &.{ task_asks, task_cancelled },
        .server_gone, .replaced, .readded, .expire_live, .expire_restored => &.{},
    } };
    try script.start();
    defer script.stop();
    var url_buffer: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/mcp", .{script.port});
    var servers = [_]mcp.Server{try mcp.Server.testingHttp(&mcp_client, "docs", url, "secret", 5_000)};
    const retention = @import("output_retention.zig");
    const root_buffer = try allocator.create([protocol.max_store_bytes]u8);
    defer allocator.destroy(root_buffer);
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    var retained: [2]retention.Entry = @splat(.{});
    var queue = retention.Queue.initialize(std.testing.io, root, .{ .used = &used, .limit = 8 * 1024 * 1024 }, &retained);
    defer queue.cleanupAll();
    var custody: [1]execution.CustodyRecord = @splat(.{});
    const host = try allocator.create(Fixture);
    defer allocator.destroy(host);
    host.* = .{ .io = io, .allocator = allocator, .lease = undefined, .store = storage, .mcp_servers = .{ .servers = &servers }, .retention = &queue };
    var host_parts: TestParts = undefined;
    host_parts.attach(host, undefined);
    var execution_state: execution_owner.Execution = undefined;
    execution_state.init(&custody, null, &host_parts.lifecycle, &host.scratch_used, null);
    const parts: action_attempt.Parts = .{ .store = storage, .lifecycle = host.lifecycle, .probes = host.probes, .custody = &execution_state.custody, .background_after_ms = 30_000 };
    const results: tool_result.Results = .{ .allocator = host.allocator, .io = host.io, .retention = host.retention };
    const changed = case == .replaced or case == .readded;
    var replacement: Script = .{ .reply = Script.jsonReply("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tools\":[]}}"), .more = &.{task_done} };
    if (changed) try replacement.start();
    defer if (changed) replacement.stop();
    var owner = try @import("server_mcp_relist.zig").Relist.init(allocator, &servers, 1);
    defer owner.deinit();
    if (case == .live_remove or changed) owner.enableLive(std.testing.io, &host.mcp_servers);
    var wake = try @import("DispatchWake.zig").init();
    defer wake.deinit();
    const unit = try allocator.create(store.LaneUnit);
    defer allocator.destroy(unit);
    var homes: [store.compiled_lanes]mcp.Home = @splat(.{});
    defer {
        _ = host.lifecycle.advance(.stopping);
        for (&homes) |*h| h.shutdown(results);
    }
    const home = &homes[storage.bindToRef(session.slice()).index];
    var drive: TaskDrive = .{
        .run = .{ .unit = unit, .home = home, .parts = parts, .results = results, .servers = host.mcp_servers },
        .script = script,
        .delayed_ack = if (delayed) &clock else null,
    };
    {
        unit.init(storage.bindToRef(session.slice()));
        unit.attach(wake.sender());
        defer unit.detach();
        defer drive.run.drain();
        const work = (try store.testing.pickHomeTool(unit)) orelse return error.MissingConnectorCall;
        try expectHere(@src(), work == .mcp);
        try std.testing.expectEqualSlices(u8, session.slice(), &work.mcp.session);
        try home.admit(parts, results, host.mcp_servers, work.mcp);
        if (case == .live_remove) {
            try drive.wait(.admitted);
            try std.testing.expectEqual(1, servers[0].pins);
            const settings = try allocator.create(@import("host_settings.zig").Settings);
            defer allocator.destroy(settings);
            settings.* = .{};
            defer settings.deinit();
            try owner.reconcile(settings, "docs", false);
            _ = try owner.serviceShared(0, true);
            while (try owner.saveCatalog(unit)) {
                unit.settleForTesting();
                owner.catalogSaved(try unit.completion().mcp_catalog, 0);
            }
            try std.testing.expect(host.mcp_servers.find("docs") == null);
            while (unit.reconcile()) {
                unit.settleForTesting();
                const check = unit.completion().standing;
                try std.testing.expectEqual(.current, try check.result);
                unit.lane.checkedLaunch(check.check);
            }
        }

        try drive.wait(.held);
        try std.testing.expectEqual(0, execution_state.custody.occupied());
        try std.testing.expectEqual(1, servers[0].pins);
        try std.testing.expectEqual(0, used.load(.acquire));
        try std.testing.expectEqual(@as(u64, 1), try store.testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE task_handed_at IS NOT NULL", .{}));
        try std.testing.expectEqual(@as(u64, 0), try store.testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NOT NULL", .{}));
        if (delayed) {
            try std.testing.expectEqual(100, try store.testing.queryU64(storage, "SELECT task_handed_at FROM action_operation", .{}));
            clock.now = taskTime(104_999);
            try std.testing.expect(!try home.start(unit, parts, results));
            clock.now = taskTime(105_000);
        }
        if (case == .stop_poll or case == .expire_poll) {
            try drive.wait(.polling);
            try std.testing.expectEqual(1, execution_state.custody.occupied());
            const entry = home.calls.tasks.held.values()[0];
            if (case == .expire_poll) entry.ttl_ms = 0 else entry.due_ms = 0;
        }
    }
    const requests: usize = switch (case) {
        .completed, .live_remove, .restart, .stop, .expire_poll => 2,
        .question, .unreadable_poll, .stop_poll => 3,
        .server_gone, .replaced, .readded, .expire_live, .expire_restored => 1,
    };
    var discovery: mcp.Discovery = .{};
    var recovered: [1]mcp.Server = undefined;
    var replacement_url: [128]u8 = undefined;
    switch (case) {
        .restart, .replaced, .readded, .server_gone, .expire_restored => {
            const target = if (changed) try std.fmt.bufPrint(&replacement_url, "http://127.0.0.1:{d}/mcp", .{replacement.port}) else url;
            if (changed) {
                const settings = try allocator.create(@import("host_settings.zig").Settings);
                defer allocator.destroy(settings);
                settings.* = .{};
                defer settings.deinit();
                if (case == .readded) {
                    try owner.reconcile(settings, "docs", false);
                    try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(std.testing.io, storage, 0));
                    try std.testing.expect(host.mcp_servers.find("docs") == null);
                }
                try @import("host_settings.zig").reserveMcp(settings, allocator, 1);
                settings.tools.mcp.len = 1;
                try settings.tools.mcp.names[0].set("docs");
                try settings.tools.mcp.values[0].url.text.set(target);
                try owner.reconcile(settings, "docs", false);
                try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(std.testing.io, storage, 0));
                try std.testing.expectEqual(.connected, owner.inspectServer("docs").?.status);
            }
            home.shutdown(results);
            home.* = .{};
            try std.testing.expectEqual(0, servers[0].pins);
            if (case == .server_gone) {
                drive.run.servers = .{};
            } else {
                storage_open = false;
                try storage.close();
                try store.testingStoreWith(&.{ .engine = engine }, storage, &tmp, io, options);
                storage_open = true;
                try store.testing.recoverOnRestart(storage);
                recovered[0] = try .testingHttp(&mcp_client, "docs", target, "rotated", 4_000);
                drive.run.servers = .{ .servers = &recovered };
            }
            for (homes[0..options.lanes]) |*h| h.register(&discovery);
            unit.init(&storage.lanes()[0]);
            unit.attach(wake.sender());
            defer unit.detach();
            defer unit.stop();
            while (try homes[0].discover(unit)) {
                unit.settleForTesting();
                try homes[0].finish(unit, parts, results, drive.run.servers, unit.completion(), false);
            }
            try std.testing.expectEqual(1, home.heldTasks());
        },
        .stop, .stop_poll => {
            var stop: protocol.SessionStopCommand = .{};
            try stop.key.set("mcp-task-stop");
            stop.session = session;
            try expectHere(@src(), storage.stopSession(&stop, .{}) == .accepted);
        },
        .completed, .live_remove, .unreadable_poll, .question, .expire_poll, .expire_live => {},
    }
    if (case == .live_remove) try std.testing.expectEqual(@as(?anyerror, null), try owner.settleForTesting(std.testing.io, storage, 0));
    {
        unit.init(storage.bindToRef(session.slice()));
        unit.attach(wake.sender());
        defer unit.detach();
        defer drive.run.drain();
        if (delayed or case == .restart) {
            try std.testing.expect(try home.start(unit, parts, results));
            _ = try drive.run.wait(.action);
        } else try drive.wait(.settled);
        if (case == .stop or case == .stop_poll or case == .question) {
            try std.testing.expectEqual(requests - 1, script.requests.load(.acquire));
            try drive.wait(.drained);
        }
        try std.testing.expect(unit.idle() and !home.busy());
    }
    try std.testing.expectEqual(requests, script.requests.load(.acquire));
    if (changed) try std.testing.expectEqual(1, replacement.requests.load(.acquire));
    try expectHere(@src(), !storage.isFenced());
    try std.testing.expectEqual(@as(usize, 0), execution_state.custody.occupied());
    try std.testing.expectEqual(0, servers[0].pins);
    for (drive.run.servers.servers) |*server| try std.testing.expectEqual(0, server.pins);
    try std.testing.expectEqual(0, used.load(.acquire));
    try std.testing.expectEqual(0, queue.occupied());
    const seen = script.seen[0..script.seen_len];
    const body_start = (std.mem.indexOf(u8, seen, "\r\n\r\n") orelse return error.MissingHttpBody) + 4;
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, seen[body_start..], .{});
    defer parsed.deinit();
    const last = parsed.value.object;
    try std.testing.expectEqualStrings(switch (case) {
        .completed, .live_remove, .unreadable_poll, .restart, .expire_poll => "tasks/get",
        .stop, .stop_poll, .question => "tasks/cancel",
        .server_gone, .replaced, .readded, .expire_live, .expire_restored => "tools/call",
    }, last.get("method").?.string);
    if (requests > 1) try std.testing.expectEqualStrings("t-1", last.get("params").?.object.get("taskId").?.string);
    const code = switch (case) {
        .completed, .live_remove, .unreadable_poll, .restart => "succeeded",
        .stop, .stop_poll, .question, .server_gone, .replaced, .readded, .expire_poll, .expire_live, .expire_restored => "indeterminate",
    };
    try std.testing.expectEqual(@as(u64, 1), try store.testing.queryU64(storage, "SELECT count(*) FROM action_operation WHERE resolution_code=?1", .{code}));
    const report = try store.testingSessionReportWithProfile(storage, &tmp, session.slice(), 1024 * 1024, .full);
    defer allocator.free(report);
    try expectHere(@src(), std.mem.indexOf(u8, report, switch (case) {
        .completed, .live_remove, .unreadable_poll, .restart => "task payload",
        .stop, .stop_poll => "stopped",
        .expire_poll, .expire_live, .expire_restored => "time to live",
        .question => "asked a question",
        .server_gone, .replaced, .readded => "no longer configured",
    }) != null);
    if (case == .completed) try expectHere(@src(), (try storage.admitNextModelAttempt(.{})) != null);
}

fn settleImageParts(storage: *store.Store, tmp: *std.testing.TmpDir, binding: store.ActionAttemptBinding) !store.ActionSettlement {
    const Capture = @import("InputCapture.zig");
    var used: std.atomic.Value(u64) = .init(0);
    var capture: Capture = undefined;
    {
        const spool = try tmp.dir.createFile(std.testing.io, "mcp-test-spool", .{ .read = true });
        errdefer spool.close(std.testing.io);
        const index = try tmp.dir.createFile(std.testing.io, "mcp-test-index", .{ .read = true });
        errdefer index.close(std.testing.io);
        try tmp.dir.deleteFile(std.testing.io, "mcp-test-spool");
        try tmp.dir.deleteFile(std.testing.io, "mcp-test-index");
        capture.init(std.testing.io, spool, index, .{ .used = &used, .limit = 1024 * 1024 });
    }
    defer capture.close();
    try capture.begin(.{ .image = .{ .assertion = .png } }, image_png.len);
    var offset: usize = 0;
    while (offset < image_png.len) {
        var allowance = image_png.len - offset;
        offset += try capture.append(image_png[offset..], &allowance, false);
    }
    try capture.end();
    return storage.settleActionAttemptParts(binding, .succeeded, try capture.seal(), .{});
}

fn expectNextRequest(storage: *store.Store, tmp: *std.testing.TmpDir, binding: store.AttemptBinding, expected: []const u8, count: usize, image: bool, retention_case: ?Case) !void {
    const allocator = std.testing.allocator;
    const adapter = @import("model_adapter.zig");
    const preparation = try allocator.create(adapter.Preparation);
    defer allocator.destroy(preparation);
    const root_buffer = try allocator.create([protocol.max_store_bytes]u8);
    defer allocator.destroy(root_buffer);
    const root_length = try tmp.dir.realPath(std.testing.io, root_buffer);
    const root = root_buffer[0..root_length];
    var used: std.atomic.Value(u64) = .init(0);
    var retained: ?@import("named_scratch.zig").Owner = null;
    defer if (retained) |*owner| {
        _ = owner.reclaim(root) catch unreachable;
    };
    preparation.page.open(binding);
    try preparation.init(std.testing.io, root, .{ .used = &used, .limit = 8 * 1024 * 1024 }, protocol.servedBuiltIns(.endpoint), null, .{}, &retained);
    defer if (preparation.state.active) preparation.cancel();
    var advances: usize = 0;
    while (true) {
        advances += 1;
        try expectHere(@src(), advances < 16384);
        var progress = preparation.advance(16384, 64);
        while (progress == .read) {
            try storage.readRequestPage(&preparation.page);
            progress = preparation.proceed();
        }
        switch (progress) {
            .read => unreachable,
            .pending => {},
            .failed => |err| return err,
            .prepared => |request| {
                defer request.deinit(std.testing.io, preparation.writer.budget);
                const bytes = try allocator.alloc(u8, @intCast(request.length));
                defer allocator.free(bytes);
                try std.testing.expectEqual(bytes.len, try request.file.readPositionalAll(std.testing.io, bytes, 0));
                const parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
                defer parsed.deinit();
                var found: usize = 0;
                for (parsed.value.object.get("input").?.array.items) |item| {
                    const kind = item.object.get("type") orelse continue;
                    if (!std.mem.eql(u8, kind.string, "function_call_output")) continue;
                    try expectHere(@src(), found < count);
                    try std.testing.expectEqualStrings(if (found == 0) "call-1" else "call-2", item.object.get("call_id").?.string);
                    const output = item.object.get("output").?;
                    if (image) {
                        const parts = output.array.items;
                        try std.testing.expectEqual(@as(usize, if (retention_case == null) 5 else 3), parts.len);
                        try std.testing.expectEqualStrings("input_text", parts[0].object.get("type").?.string);
                        const first = parts[0].object.get("text").?.string;
                        if (retention_case != null) {
                            try std.testing.expect(std.mem.indexOf(u8, first, "[Image unavailable: invalid base64]") != null);
                            try std.testing.expect(std.mem.indexOf(u8, first, "not-base64-secret") == null);
                        } else try std.testing.expectEqualStrings("before", first);
                        try std.testing.expectEqualStrings("input_image", parts[1].object.get("type").?.string);
                        try std.testing.expectEqualStrings("data:image/png;base64," ++ image_b64, parts[1].object.get("image_url").?.string);
                        if (retention_case == null) {
                            try std.testing.expectEqualStrings("data:image/webp;base64," ++ media.fixtureBase64(media.webp_fixture), parts[2].object.get("image_url").?.string);
                            try std.testing.expectEqualStrings("data:image/gif;base64," ++ media.fixtureBase64(media.gif_fixture), parts[3].object.get("image_url").?.string);
                        }
                        try std.testing.expectEqualStrings("input_text", parts[parts.len - 1].object.get("type").?.string);
                        const last = parts[parts.len - 1].object.get("text").?.string;
                        if (retention_case) |rc| {
                            try std.testing.expect(std.mem.indexOf(u8, last, "more bytes not shown") != null);
                            try std.testing.expect(std.mem.indexOf(u8, last, "END-OF-TEXT") == null);
                            switch (rc) {
                                .retention_saved => try std.testing.expect(std.mem.indexOf(u8, last, "Full output: ") != null),
                                .retention_refused, .retention_tight => try std.testing.expect(std.mem.indexOf(u8, last, "Full output was not retained.") != null),
                                .retention_no_bash => try std.testing.expect(std.mem.indexOf(u8, last, "Full output") == null),
                                else => unreachable,
                            }
                        } else try std.testing.expectEqualStrings("after", last);
                    } else try expectHere(@src(), std.mem.indexOf(u8, output.string, expected) != null);
                    found += 1;
                }
                try std.testing.expectEqual(count, found);
                break;
            },
        }
    }
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
}

fn expectHere(source: std.builtin.SourceLocation, condition: bool) !void {
    if (!condition) {
        std.debug.print("MCP regression assertion at {s}:{d}\n", .{ source.file, source.line });
        return error.TestUnexpectedResult;
    }
}

test "MCP HTTP sends every admitted request concurrently even when no reply arrives" {
    const Running = @import("mcp/Running.zig");
    const hs = @import("host_settings.zig");
    const runtime = @import("server_mcp_settings.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var listener = try (try std.Io.net.IpAddress.parseLiteral("127.0.0.1:0")).listen(io, .{ .kernel_backlog = 128 });
    defer listener.deinit(io);
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    try hs.reserveMcp(settings, gpa, 1);
    settings.tools.mcp.len = 1;
    try settings.tools.mcp.names[0].set("docs");
    var url: [128]u8 = undefined;
    try settings.tools.mcp.values[0].url.text.set(try std.fmt.bufPrint(&url, "http://127.0.0.1:{d}/mcp", .{listener.socket.address.getPort()}));
    const hosts = runtime.Population.fromSettings(settings);
    const calls = 65;
    var connections = try runtime.Connections.initWithCapacity(gpa, io, settings, "/", null, hosts, calls);
    defer connections.deinit(gpa);
    const server = connections.find("docs").?.sendable().?;
    const requests = try gpa.alloc(Running, calls + runtime.Population.backgroundStreams(hosts.endpoints));
    defer gpa.free(requests);
    var count: usize = 0;
    defer for (requests[0..count]) |*request| request.deinit();
    for (requests) |*request| {
        try request.start(gpa, .{ .target = .{ .http = server }, .client = runtime.client, .request = .{ .task = .{ .method = .get, .task_id = "held" } }, .id = 1, .server_name = "docs", .timeout_ms = 60_000 }, 0);
        count += 1;
    }
    try poll.waitUntil(io, poll.after(io, .fromSeconds(10)), requests, struct {
        fn sent(all: []Running) !bool {
            var pending = false;
            for (all) |*request| {
                if (request.step(1, .observe) == .ended) return error.UnexpectedResponse;
                if (!request.channel.http.requestSent()) pending = true;
            }
            return !pending;
        }
    }.sent);
}
