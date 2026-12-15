const tests = @import("../tests.zig");
const std = @import("std");
const protocol = @import("../../protocol.zig");
const tool_defs = @import("../../tools.zig");
const sqlite = @import("../sqlite.zig");
const Store = @import("../Store.zig").Store;
const action_domain = @import("../domain/action.zig");
const store_testing = @import("../testing.zig");

const Runner = tool_defs.Runner;
const runners = [_]Runner{ .bash, .mcp, .read_image, .github_pr_watch };
const State = enum { unattempted, stopped, recovered };
const unknown_tool_indeterminate = "The Host stopped while this Action was running, and its tool is no longer known. It was not automatically repeated.";

const records = tests.testingHostToolRecords(&.{
    .{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a docs page.", .input_schema = "{\"type\":\"object\"}" },
});
const digests = blk: {
    @setEvalBranchQuota(1_000_000);
    var out: [records.len][32]u8 = undefined;
    for (&records, &out) |*record, *digest| digest.* = tool_defs.recordDigest(record);
    break :blk out;
};
const host_tool_set: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };

fn toolName(runner: Runner) []const u8 {
    return switch (runner) {
        .bash => "bash",
        .mcp => "fetch_page",
        .read_image => "read_image",
        .github_pr_watch => "watch_github",
        else => unreachable,
    };
}

fn settleCall(storage: *Store, tmp: *std.testing.TmpDir, runner: Runner, comptime key: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    var configure = try store_testing.completeConfiguration(key, "", try store_testing.canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
    configure.configuration.tools = try .of(&.{toolName(runner)});
    configure.configuration.permission_mode.state = .value;
    try configure.configuration.permission_mode.value.set("bypass");
    const configured = try storage.configure(&configure, .{});
    try std.testing.expect(configured == .accepted);
    const session = configured.accepted.session;
    try store_testing.submitTestMessage(storage, tmp, key ++ "-input", key ++ "-message", session.slice(), "run the tool");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const arguments, const encoded = switch (runner) {
        .bash => .{ "{\"cmd\":\"true\",\"description\":\"Run no-op command\",\"timeout_ms\":null}", "{\\\"cmd\\\":\\\"true\\\",\\\"description\\\":\\\"Run no-op command\\\",\\\"timeout_ms\\\":null}" },
        .read_image => .{ "{\"path\":\"./image.png\"}", "{\\\"path\\\":\\\"./image.png\\\"}" },
        .github_pr_watch => .{ "{\"url\":\"https://github.com/org/repo/pull/42\"}", "{\\\"url\\\":\\\"https://github.com/org/repo/pull/42\\\"}" },
        else => .{ "{}", "{}" },
    };
    try tests.settleCallsForTesting(storage, tmp, model, key ++ "-calls", &.{
        .{ .item_id = key ++ "-item", .name = toolName(runner), .encoded_call_id = key ++ "-call", .decoded_call_id = key ++ "-call", .encoded_arguments = encoded, .decoded_arguments = arguments },
    });
    return session;
}

fn loseCallName(storage: *Store, action_id: u64) !void {
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
    try store_testing.sqlite_only.exec(storage, "UPDATE model_output_item SET name_content_id=999999 WHERE call_ordinal IS NOT NULL AND operation_id=(SELECT parent_operation_id FROM action_operation WHERE action_id=?1)", .{action_id});
}

fn nextAny(storage: *Store) !?action_domain.ReadyAction {
    inline for (runners) |runner| {
        if (try storage.nextAction(runner, .{ .free_credit = .one, .mcp_open = true })) |ready| return ready;
    }
    return null;
}

fn expectResolution(storage: *Store, action_id: u64, code: []const u8, text: []const u8) !void {
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code=?2 AND c.digest=?3", .{ action_id, code, store_testing.Blob{ .bytes = &protocol.contentDigest(text) } }));
}

test "an admitted watch_github_pr keeps its name and PR scope after the catalog changes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, &host_tool_set);
    defer storage.close() catch unreachable;
    const session = try settleCall(&storage, &tmp, .github_pr_watch, "legacy-watch");
    const legacy = "watch_github_pr";
    try store_testing.sqlite_only.restoreLegacyPullRequestWatch(&storage);

    const report = try tests.testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
    defer std.testing.allocator.free(report);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, report, .{});
    defer parsed.deinit();
    const settings = parsed.value.object.get("session").?.object;
    for ([_][]const u8{ "tools", "loaded_tools" }) |field| try std.testing.expectEqual(@as(usize, 0), settings.get(field).?.array.items.len);
    const action = parsed.value.object.get("actions").?.object.get("unresolved").?.array.items[0];
    try std.testing.expectEqualStrings(legacy, action.object.get("tool").?.string);
    try std.testing.expectEqualStrings("bypass", action.object.get("authorization").?.string);
    const selected = (try nextAny(&storage)).?;
    try std.testing.expectEqual(Runner.github_pr_watch, selected.runner);
    const binding = (try storage.admitActionAttempt(selected, 300_000, .{})).?.permit.binding;
    var input: action_domain.ActionExecutionInput = undefined;
    try storage.readActionExecutionInput(.github_pr_watch, binding, &input);
    try std.testing.expect(input.runner.github_pr_watch.legacy_pr);
}

test "a call whose name content is gone is never selected, and settles and recovers without a runner's wording" {
    inline for (runners) |runner| for (std.enums.values(State)) |state| {
        errdefer std.debug.print("runner={s} state={s}\n", .{ @tagName(runner), @tagName(state) });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try store_testing.testingStoreToolSet(&storage, &tmp, std.testing.io, &host_tool_set);
        defer storage.close() catch unreachable;
        const session = try settleCall(&storage, &tmp, runner, "content-gone");
        const action_id = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation", .{});
        switch (state) {
            .unattempted => {
                try loseCallName(&storage, action_id);
                try std.testing.expectEqual(@as(?action_domain.ReadyAction, null), try nextAny(&storage));
                try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT attempt_ordinal FROM action_operation WHERE action_id=?1", .{action_id}));
            },
            .stopped => {
                const selected = (try nextAny(&storage)).?;
                const binding = (try storage.admitActionAttempt(selected, 300_000, .{})).?.permit.binding;
                try loseCallName(&storage, action_id);
                var stop = try tests.completeSessionStop("content-gone-stop", session.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                try std.testing.expectEqual(action_domain.ActionSettlement.Outcome.session_stop, (try storage.settleActionAttempt(binding, .succeeded, "The tool finished.", .{})).outcome);
                try expectResolution(&storage, action_id, "cancelled", "Action was stopped.");
            },
            .recovered => {
                const selected = (try nextAny(&storage)).?;
                _ = (try storage.admitActionAttempt(selected, 300_000, .{})).?;
                try loseCallName(&storage, action_id);
                try std.testing.expect(try storage.recoverOneUncertainAction(action_domain.ActiveOperationFilter.empty()));
                try std.testing.expect(!try storage.recoverOneUncertainAction(action_domain.ActiveOperationFilter.empty()));
                try expectResolution(&storage, action_id, "indeterminate", unknown_tool_indeterminate);
            },
        }
        try std.testing.expectEqual(@as(?action_domain.ReadyAction, null), try nextAny(&storage));
        try std.testing.expect(!storage.isFenced());
    };
}

test "a waiting message a database team deleted is admitted and the Turn runs without it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.testingSqliteStore(&storage, &tmp, std.testing.io);
    defer storage.close() catch unreachable;
    const session = try store_testing.configureTestSession(&storage, "gone-waiting");
    try store_testing.submitTestMessage(&storage, &tmp, "gone-waiting-one", "gone-waiting-one", session.slice(), "question");
    const message = try store_testing.queryU64(&storage, "SELECT content_id FROM admission WHERE session_ref=?1", .{session.slice()});
    try sqlite.exec(storage.sqliteDatabase(), "PRAGMA foreign_keys=OFF");
    try store_testing.sqlite_only.exec(&storage, "DELETE FROM content WHERE content_id=?1", .{message});
    const attempt = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var view: store_testing.TestingPage = undefined;
    view.open(&storage, attempt);
    defer view.close();
    var settings: @import("../domain/historical.zig").HistoricalSettings = undefined;
    try view.settings(&settings);
    try std.testing.expect(try view.validateOutputsStep());
    _ = try view.coverage();
    var cursor: tests.TestingHistoryCursor = .{};
    var rendered: [64]u8 = undefined;
    try std.testing.expectEqualStrings("", try tests.renderTestingEntry(&view, (try cursor.next(&view)).?, &rendered));
    try std.testing.expect(!storage.isFenced());
}
