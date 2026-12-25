const shared_fixtures = @import("../tests.zig");
const std = @import("std");
const testing_live = @import("../testing_live.zig");
const protocol = @import("../../protocol.zig");
const wire_request = @import("../../wire_request.zig");
const tool_defs = @import("../../tools.zig");
const store_core = @import("../Store.zig");
const Store = store_core.Store;
const MessageCutoff = @import("../../attempt.zig").MessageCutoff;
const session_facts = @import("../domain/session_facts.zig");
const action_domain = @import("../domain/action.zig");
const content_domain = @import("../domain/content.zig");
const store_testing = @import("../testing.zig");
const change_ring = @import("../../change_ring.zig");
const store_slice = @import("../../store_slice.zig");
const attempt = @import("../../attempt.zig");
const DispatchWake = @import("../../DispatchWake.zig");
const LaneUnit = @import("../lane_unit.zig").Unit;
const ActionSettlement = action_domain.ActionSettlement;
const ActiveOperationFilter = action_domain.ActiveOperationFilter;
const ContentReader = content_domain.ContentReader;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const submitTestMessage = store_testing.submitTestMessage;
const TestingCall = shared_fixtures.TestingCall;
const TestingSessionReport = shared_fixtures.TestingSessionReport;
const TwinRounds = shared_fixtures.TwinRounds;
const completeSessionStop = shared_fixtures.completeSessionStop;
const configureTestSessionAsk = shared_fixtures.configureTestSessionAsk;
const expectContent = shared_fixtures.expectContent;
const settleCallsForTesting = shared_fixtures.settleCallsForTesting;
const settleTwoActionsForTesting = shared_fixtures.settleTwoActionsForTesting;
const testingContentReference = shared_fixtures.testingContentReference;
const testingHostToolRecords = shared_fixtures.testingHostToolRecords;
const testingSessionReport = shared_fixtures.testingSessionReport;
const testingSessionReportWithProfile = shared_fixtures.testingSessionReportWithProfile;
const transition = @import("../transition.zig");
const InputCapture = @import("../../InputCapture.zig");
const content_parts = @import("../domain/content_parts.zig");
const agents_md_domain = @import("../domain/agents_md.zig");

const expectActionEvidence = store_testing.expectActionEvidence;

test "allow once survives mode changes and reopen without granting another Attempt" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var storage_open = true;
            defer if (storage_open) storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "allow-config");
            try submitTestMessage(&storage, &tmp, "allow-input", "allow-message", session.slice(), "propose");
            const model_binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, model_binding, "allow-metadata");
            try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
            const action_id = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation", .{});
            const sibling_id = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation", .{});
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = action_id, .decision = .allow_once };
            try allow.key.set("allow-first");
            try allow.session.set(session.slice());
            const accepted = storage.decidePermission(&allow, .{});
            try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed);

            var changed = allow;
            changed.decision = .deny;
            try std.testing.expect(storage.decidePermission(&changed, .{}) == .conflict);
            changed = allow;
            changed.action_id = sibling_id;
            try std.testing.expect(storage.decidePermission(&changed, .{}) == .conflict);
            changed = allow;
            try changed.key.set("allow-again");
            const fresh = storage.decidePermission(&changed, .{});
            try std.testing.expect(fresh == .rejected and !fresh.rejected.replayed);
            try std.testing.expectEqual(protocol.PermissionDecisionRejection.action_not_pending, fresh.rejected.code);

            var update: wire_request.ConfigureCommand = .{};
            try update.key.set("allow-mode-change");
            try update.session.set(session.slice());
            update.configuration.permission_mode.state = .value;
            try update.configuration.permission_mode.value.set("bypass");
            try std.testing.expect(try storage.configure(&update, .{}) == .accepted);
            for (0..2) |pass| {
                if (pass == 1) {
                    try storage.close();
                    storage_open = false;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    storage_open = true;
                }
                const replay = storage.decidePermission(&allow, .{});
                try std.testing.expect(replay == .accepted and replay.accepted.replayed);
                const bytes = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
                defer std.testing.allocator.free(bytes);
                const report = try std.json.parseFromSlice(TestingSessionReport, std.testing.allocator, bytes, .{ .ignore_unknown_fields = true });
                defer report.deinit();
                try std.testing.expectEqual(@as(usize, 2), report.value.actions.unresolved.len);
                try std.testing.expectEqualStrings("allow_once", report.value.actions.unresolved[0].authorization);
                for (report.value.actions.unresolved) |action| try std.testing.expectEqualStrings("1", action.permission_revision);
            }
            const action = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
            try std.testing.expectEqual(action_id, action.action_id);
            try std.testing.expect(storage.decidePermission(&allow, .{}).accepted.replayed);
            try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
        }
    }.run);
}

test "a foreign Session cannot claim or settle another Session's live model and Action keys" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "owner", "bypass");
            const other = try configureTestSessionAsk(&storage, "other");
            _ = try NativePromotion.propose(&storage, &tmp, session.slice());
            const selected = (try storage.nextAction(.bash, .fromFree(1, true))).?;
            try std.testing.expectEqualStrings(session.slice(), &selected.session);
            var wrong = selected;
            wrong.session = other.slice()[0..@import("../../session_id.zig").bytes].*;
            try storage.resolveAction(wrong, .failed, "foreign", .{});
            try std.testing.expect(try storage.admitActionAttempt(wrong, 1000, .{}) == null);
            var input: action_domain.ActionExecutionInput = undefined;
            const action = (try storage.admitNextBash(.fromFree(1, true), 1000, .{}, &input)).?.permit.binding;
            try std.testing.expectEqual(selected.session, action.session);
            var stale = action;
            stale.session = wrong.session;
            try storage.revokeActionSender(stale);
            const handle = input.sender_handle.slice();
            try std.testing.expectEqual(.unknown_handle, (try storage.publishActionValueFrom(stale.session, handle, "value", "foreign", .{})).refused);
            try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "value", "local")) == .accepted);
            try std.testing.expectEqual(.unknown_handle, (try storage.publishActionValueFrom(stale.session, handle, "value", "local", .{})).refused);
            try std.testing.expect((try storage.publishActionValueFrom(action.session, handle, "value", "local", .{})).accepted.replayed);
            try std.testing.expectError(error.StaleActionAttemptBinding, storage.settleActionAttempt(stale, .failed, "foreign", .{}));
            _ = try storage.settleActionAttempt(action, .succeeded, "local", .{});
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(selected.session, model.session);
            var foreign = model;
            foreign.session = wrong.session;
            try std.testing.expectError(error.StaleAttemptBinding, storage.claimModelAuthRefresh(foreign));
            try std.testing.expectError(error.StaleAttemptBinding, storage.settleModelAttemptFailure(foreign, .{ .uncorrelated = "provider_http_422" }, .ordinary, .{}));
            try std.testing.expectError(error.StaleAttemptBinding, NativePromotion.finishModel(&storage, &tmp, foreign));
            try NativePromotion.finishModel(&storage, &tmp, model);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "earlier Action settlement remains authoritative after Session stop" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;

            const allocated_session_0 = try configureTestSessionAsk(&storage, "settlement-first-config");
            try submitTestMessage(
                &storage,
                &tmp,
                "settlement-first-message",
                "settlement-first-message",
                allocated_session_0.slice(),
                "execute",
            );
            const model_binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{.{
                .item_id = "settlement-first-item",
                .name = "bash",
                .encoded_call_id = "settlement-first-call",
                .decoded_call_id = "settlement-first-call",
                .encoded_arguments = "{\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}",
                .decoded_arguments = "{\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}",
            }};
            try settleCallsForTesting(&storage, &tmp, model_binding, "settlement-first-metadata", &calls);
            const action_id = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation", .{});
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = action_id, .decision = .allow_once };
            try allow.key.set("settlement-first-allow");
            try allow.session.set(allocated_session_0.slice());
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            const action_binding = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;

            try std.testing.expectEqual(
                ActionSettlement.Outcome.effect,
                (try storage.settleActionAttempt(action_binding, .succeeded, "Original Bash result.", .{})).outcome,
            );
            const original_content_id = try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation", .{});
            const original_content_count = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
            try std.testing.expectError(
                error.StaleActionAttemptBinding,
                storage.settleActionAttempt(action_binding, .failed, "Late replacement.", .{}),
            );
            try std.testing.expectEqual(
                original_content_count,
                try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}),
            );

            var stop = try completeSessionStop("settlement-first-stop", allocated_session_0.slice());
            const accepted = storage.stopSession(&stop, .{});
            try std.testing.expect(accepted == .accepted);
            try std.testing.expectEqual(model_binding.turn_id, accepted.accepted.selection.selected_turn_id.?);
            try std.testing.expectEqual(protocol.SessionStopCompletion.completed, accepted.accepted.completion);
            try std.testing.expectEqual(original_content_id, try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation", .{}));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code='succeeded'", .{}));
            const result_metadata = try testingContentReference(&storage, original_content_id);
            try expectContent(&storage, result_metadata, "Original Bash result.");
            try std.testing.expectError(
                error.StaleActionAttemptBinding,
                storage.settleActionAttempt(action_binding, .cancelled, "Late stop result.", .{}),
            );
            try std.testing.expectEqual(
                original_content_count,
                try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}),
            );
            try submitTestMessage(
                &storage,
                &tmp,
                "settlement-first-later",
                "settlement-first-later",
                allocated_session_0.slice(),
                "later",
            );
            const stop_replay = storage.stopSession(&stop, .{});
            try std.testing.expect(stop_replay == .accepted);
            try std.testing.expect(stop_replay.accepted.replayed);
            try std.testing.expectEqual(accepted.accepted.selection, stop_replay.accepted.selection);
            try std.testing.expect(
                (try store_testing.observeCommandForTesting(&storage, "settlement-first-later")).kind.message.?.queue.?.state == .queued,
            );
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM turn WHERE session_ref=?1 AND outcome_code='cancelled'", .{allocated_session_0.slice()}));
        }
    }.run);
}

const test_bash_arguments = "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}";
const test_bash_decoded = "{\"description\":\"Run\",\"cmd\":\"true\",\"timeout_ms\":null}";
const test_part_texts = [_][]const u8{ "Result part one.", "Result part two." };
pub const test_agents_md = [_]agents_md_domain.Candidate{.{ .directory = "/repo", .text = "# AGENTS.md instructions for /repo\n\n<INSTRUCTIONS>\nroot\n</INSTRUCTIONS>" }};

pub fn queueTestBash(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, comptime label: []const u8) !void {
    try submitTestMessage(storage, tmp, label ++ "-message", label ++ "-message", session, "run");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    try settleCallsForTesting(storage, tmp, model, label ++ "-metadata", &.{.{
        .item_id = label ++ "-item",
        .name = "bash",
        .encoded_call_id = label ++ "-call",
        .decoded_call_id = label ++ "-call",
        .encoded_arguments = test_bash_arguments,
        .decoded_arguments = test_bash_decoded,
    }});
}

pub fn admitTestBash(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, comptime label: []const u8) !action_domain.ActionAttemptBinding {
    try queueTestBash(storage, tmp, session, label);
    return (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
}

pub fn stopSessionForTesting(storage: *Store, key: []const u8, session: []const u8) !void {
    var stop = try completeSessionStop(key, session);
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
}

pub fn expectResolution(storage: *Store, action_id: u64, code: []const u8, text: []const u8) !void {
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id " ++
        "WHERE a.action_id=?1 AND a.resolution_code=?2 AND c.digest=?3", .{ action_id, code, store_testing.Blob{ .bytes = &protocol.contentDigest(text) } }));
}

fn expectPartRows(storage: *Store, action_id: u64, texts: []const []const u8) !void {
    try std.testing.expectEqual(@as(u64, texts.len), try store_testing.queryU64(storage, "SELECT count(*) FROM content_part p JOIN action_operation a ON a.resolution_content_id=p.content_id " ++
        "WHERE a.action_id=?1", .{action_id}));
    for (texts, 0..) |text, ordinal| {
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) FROM content_part p JOIN action_operation a ON a.resolution_content_id=p.content_id " ++
            "JOIN content c ON c.content_id=p.part_content_id WHERE a.action_id=?1 AND p.ordinal=?2 AND c.digest=?3", .{
            action_id,
            @as(u64, @intCast(ordinal)),
            store_testing.Blob{ .bytes = &protocol.contentDigest(text) },
        }));
    }
}

pub fn sessionCaptures(storage: *Store, session: []const u8) !u64 {
    return store_testing.queryU64(storage, "SELECT count(*) FROM context_capture WHERE session_ref=?1 AND kind='agents_md'", .{session});
}

fn openCapture(tmp: *std.testing.TmpDir, comptime name: []const u8, used: *std.atomic.Value(u64), capture: *InputCapture) !void {
    const spool = try tmp.dir.createFile(std.testing.io, name ++ "-spool", .{ .read = true });
    errdefer spool.close(std.testing.io);
    const index = try tmp.dir.createFile(std.testing.io, name ++ "-index", .{ .read = true });
    errdefer index.close(std.testing.io);
    try tmp.dir.deleteFile(std.testing.io, name ++ "-spool");
    try tmp.dir.deleteFile(std.testing.io, name ++ "-index");
    capture.init(std.testing.io, spool, index, .{ .used = used, .limit = 4 * 1024 * 1024 });
}

fn appendTextParts(capture: *InputCapture, texts: []const []const u8) !void {
    for (texts) |text| {
        try capture.begin(.text, text.len);
        var at: usize = 0;
        while (at < text.len) {
            var allowance = text.len - at;
            at += try capture.append(text[at..], &allowance, false);
        }
        try capture.end();
    }
}

test "an attempted Action skips earlier stops and reports the earliest selecting command" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const peer = try store_testing.configureTestSession(&storage, "stop-peer-config");
            const fixed = try admitTestBash(&storage, &tmp, peer.slice(), "stop-peer");
            const session = try store_testing.configureTestSession(&storage, "stop-order-config");
            const action = try admitTestBash(&storage, &tmp, session.slice(), "stop-order");
            try submitTestMessage(&storage, &tmp, "after-launch", "after-launch", session.slice(), "next");
            var previous: u64 = 0;
            var first: u64 = 0;
            const select = "INSERT INTO command(command_key,kind,target,input_digest,accepted,code,revision,created,command_seq,session_ref,selected_turn_id,admission_cutoff,action_cutoff,stopped_at,parent_caused) " ++
                "SELECT ?1,3,session_ref,zeroblob(32),1,'accepted',0,0,?2,session_ref,CASE WHEN ?3=1 THEN turn_id END,0,?4,1,0 FROM turn WHERE session_ref=?5";
            var first_direct: u64 = 0;
            var first_hit: [2]u64 = undefined;
            for ([_]u64{ 1, 32, 512 }) |count| {
                try shared_fixtures.addEarlierStops(&storage, session.slice(), previous, count, action.action_id - 1);
                previous = count;
                var work: store_testing.ReadWork = .{};
                try work.begin(case, &storage);
                defer work.cancel();
                try std.testing.expect(try storage.actionSupersededByStop(fixed) == null);
                try std.testing.expect(try storage.actionSupersededByStop(action) == null);
                try std.testing.expect(try storage.messageAfterActionLaunch(action, 0));
                const units = try work.finish();
                if (count == 1) first = units;
                errdefer std.debug.print("{d} stops used {d} reads, first used {d}\n", .{ count, units, first });
                try std.testing.expect(units > 0 and units <= first + 16);
                try store_testing.exec(&storage, "INSERT INTO action_stop(stop_key,source_action_id,target_action_id) VALUES('direct',?1,?2)", .{ fixed.action_id, action.action_id });
                var direct: store_testing.ReadWork = .{};
                try direct.begin(case, &storage);
                defer direct.cancel();
                try std.testing.expectEqualStrings("rui.core/action-stop", (try storage.actionSupersededByStop(action)).?.command_key.slice());
                const direct_units = try direct.finish();
                if (count == 1) first_direct = direct_units;
                try std.testing.expect(direct_units > 0 and direct_units <= first_direct + 16);
                try store_testing.exec(&storage, "DELETE FROM action_stop WHERE stop_key='direct'", .{});
                for ([_][]const u8{ "turn", "cutoff" }, 0..) |earliest, order| {
                    const turn_first = order == 0;
                    try store_testing.exec(&storage, select, .{ "turn", @as(u64, if (turn_first) 1001001 else 1001002), 1, action.action_id - @intFromBool(turn_first), session.slice() });
                    try std.testing.expectEqualStrings("turn", (try storage.actionSupersededByStop(action)).?.command_key.slice());
                    try std.testing.expect(!try storage.messageAfterActionLaunch(action, 0));
                    try store_testing.exec(&storage, select, .{ "cutoff", @as(u64, if (turn_first) 1001002 else 1001001), 0, action.action_id, session.slice() });
                    try store_testing.exec(&storage, select, .{ "later", 1001003, 0, action.action_id + 1, session.slice() });
                    var hit: store_testing.ReadWork = .{};
                    try hit.begin(case, &storage);
                    defer hit.cancel();
                    try std.testing.expect(try storage.actionSupersededByStop(fixed) == null);
                    try std.testing.expectEqualStrings(earliest, (try storage.actionSupersededByStop(action)).?.command_key.slice());
                    const reads = try hit.finish();
                    if (count == 1) first_hit[order] = reads;
                    errdefer std.debug.print("{s} first after {d} stops used {d} reads, first used {d}\n", .{ earliest, count, reads, first_hit[order] });
                    try std.testing.expect(reads > 0 and reads <= first_hit[order] + 16);
                    try store_testing.exec(&storage, "DELETE FROM command WHERE command_key='turn'", .{});
                    try std.testing.expectEqualStrings("cutoff", (try storage.actionSupersededByStop(action)).?.command_key.slice());
                    try store_testing.exec(&storage, "DELETE FROM command WHERE command_key IN ('cutoff','later')", .{});
                }
            }
        }
    }.run);
}

test "stopped action attempt through transition keeps the caller's saving and stores the stop text" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try store_testing.configureTestSession(&storage, "stopped-saving-config");
            const action = try admitTestBash(&storage, &tmp, session.slice(), "stopped-saving");
            try stopSessionForTesting(&storage, "stopped-saving-stop", session.slice());

            var saving: content_parts.Saving = try .init(.{ .text = .{ .slice = "Caller result." } });
            const reference = saving.reference;
            const source = saving.source;
            var stopped: content_parts.Saving = undefined;
            var captures: agents_md_domain.Saving = .{ .candidates = &.{} };
            const settled = try transition.apply(storage.testingLane(), action_domain.SettleAttempt, .{
                .binding = action,
                .code = .succeeded,
                .result = "The tool finished.",
                .saving = &saving,
                .stopped = &stopped,
                .captures = &captures,
                .io = std.testing.io,
            }, .{});
            try std.testing.expectEqual(ActionSettlement.Outcome.session_stop, settled.outcome);
            try std.testing.expect(!settled.kept);
            try std.testing.expect(std.meta.eql(reference, saving.reference));
            try std.testing.expect(std.meta.eql(source, saving.source));
            try expectResolution(&storage, action.action_id, "cancelled", "Cancelled by Session stop.");
        }
    }.run);
}

fn settleActionUnit(storage: *Store, item: Store.ActionSettleItem) !ActionSettlement {
    var unit: @import("../lane_unit.zig").Unit = .{ .lane = storage.bindTo(&item.binding.session) };
    try unit.settleAction(item, false);
    while (!unit.advance()) unit.awaitForTesting();
    return unit.completion().action.result;
}

test "lane action settlement matches the single path" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const single_session = try store_testing.configureTestSession(&storage, "unit-one-single-config");
            const single = try admitTestBash(&storage, &tmp, single_session.slice(), "unit-one-single");
            const batch_session = try store_testing.configureTestSession(&storage, "unit-one-batch-config");
            const batch = try admitTestBash(&storage, &tmp, batch_session.slice(), "unit-one-batch");

            const text = "Bash result for one item.";
            const single_settled = try storage.settleActionAttemptResult(single, .succeeded, .{ .value = .{ .text = text } }, .{});
            const result = settleActionUnit(&storage, .{ .binding = batch, .code = .succeeded, .result = .{ .value = .{ .text = text } }, .faults = .{} });
            try std.testing.expectEqual(single_settled, try result);
            try expectResolution(&storage, single.action_id, "succeeded", text);
            try expectResolution(&storage, batch.action_id, "succeeded", text);
        }
    }.run);
}

test "lane action settlement matches the single path for parts and AGENTS.md captures" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const single_session = try store_testing.configureTestSession(&storage, "unit-parts-single-config");
            const single = try admitTestBash(&storage, &tmp, single_session.slice(), "unit-parts-single");
            const batch_session = try store_testing.configureTestSession(&storage, "unit-parts-batch-config");
            const batch = try admitTestBash(&storage, &tmp, batch_session.slice(), "unit-parts-batch");

            var used: std.atomic.Value(u64) = .init(0);
            var single_capture: InputCapture = undefined;
            try openCapture(&tmp, "unit-parts-single", &used, &single_capture);
            defer single_capture.close();
            try appendTextParts(&single_capture, &test_part_texts);
            var batch_capture: InputCapture = undefined;
            try openCapture(&tmp, "unit-parts-batch", &used, &batch_capture);
            defer batch_capture.close();
            try appendTextParts(&batch_capture, &test_part_texts);

            const single_settled = try storage.settleActionAttemptResult(single, .succeeded, .{ .value = .{ .parts = try single_capture.seal() }, .agents_md = &test_agents_md }, .{});
            const result = settleActionUnit(&storage, .{ .binding = batch, .code = .succeeded, .result = .{ .value = .{ .parts = try batch_capture.seal() }, .agents_md = &test_agents_md }, .faults = .{} });
            try std.testing.expectEqual(single_settled, try result);
            try expectPartRows(&storage, single.action_id, &test_part_texts);
            try expectPartRows(&storage, batch.action_id, &test_part_texts);
            try std.testing.expectEqual(@as(u64, 1), try sessionCaptures(&storage, single_session.slice()));
            try std.testing.expectEqual(@as(u64, 1), try sessionCaptures(&storage, batch_session.slice()));
        }
    }.run);
}

test "action settlement unit refuses empty text before entering the attempt" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try store_testing.configureTestSession(&storage, "unit-empty-one-config");
            const action = try admitTestBash(&storage, &tmp, session.slice(), "unit-empty-one");

            const result = settleActionUnit(&storage, .{ .binding = action, .code = .succeeded, .result = .{ .value = .{ .text = "" } }, .faults = .{} });
            try std.testing.expectError(error.InvalidActionResult, result);
            try std.testing.expectEqual(
                ActionSettlement.Outcome.effect,
                (try storage.settleActionAttempt(action, .succeeded, "Still open.", .{})).outcome,
            );
            try expectResolution(&storage, action.action_id, "succeeded", "Still open.");
        }
    }.run);
}

test "invalid action text leaves another lane free to commit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (storage.lanes().len < 2) return;
            const count: u8 = @intCast(storage.lanes().len);
            const bad_session = try store_testing.configureTestSessionHomedOn(&storage, 0, count, "unit-empty-bad");
            const good_session = try store_testing.configureTestSessionHomedOn(&storage, 1, count, "unit-empty-good");
            const bad = try admitTestBash(&storage, &tmp, bad_session.slice(), "unit-empty-bad");
            const good = try admitTestBash(&storage, &tmp, good_session.slice(), "unit-empty-good");

            const result = settleActionUnit(&storage, .{ .binding = bad, .code = .succeeded, .result = .{ .value = .{ .text = "" } }, .faults = .{} });
            const other = settleActionUnit(&storage, .{ .binding = good, .code = .succeeded, .result = .{ .value = .{ .text = "Good Bash result." } }, .faults = .{} });
            try std.testing.expectError(error.InvalidActionResult, result);
            try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try other).outcome);
            try expectResolution(&storage, good.action_id, "succeeded", "Good Bash result.");
            try std.testing.expectEqual(
                ActionSettlement.Outcome.effect,
                (try storage.settleActionAttempt(bad, .succeeded, "Recovered Bash result.", .{})).outcome,
            );
        }
    }.run);
}

test "stale binding in an action settlement unit fails that item and leaves the lane usable" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const stale_session = try store_testing.configureTestSession(&storage, "unit-stale-one-config");
            const stale = try admitTestBash(&storage, &tmp, stale_session.slice(), "unit-stale-one");
            _ = try storage.settleActionAttempt(stale, .succeeded, "First Bash result.", .{});

            const result = settleActionUnit(&storage, .{ .binding = stale, .code = .succeeded, .result = .{ .value = .{ .text = "Late Bash result." } }, .faults = .{} });
            try std.testing.expectError(error.StaleActionAttemptBinding, result);
            try expectResolution(&storage, stale.action_id, "succeeded", "First Bash result.");

            const following_session = try store_testing.configureTestSession(&storage, "unit-stale-one-following-config");
            const following = try admitTestBash(&storage, &tmp, following_session.slice(), "unit-stale-one-following");
            try std.testing.expectEqual(
                ActionSettlement.Outcome.effect,
                (try storage.settleActionAttempt(following, .succeeded, "Following Bash result.", .{})).outcome,
            );
            try expectResolution(&storage, following.action_id, "succeeded", "Following Bash result.");
        }
    }.run);
}

test "a stale binding leaves another lane free to commit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (storage.lanes().len < 2) return;
            const count: u8 = @intCast(storage.lanes().len);
            const stale_session = try store_testing.configureTestSessionHomedOn(&storage, 0, count, "unit-stale-many-stale");
            const live_session = try store_testing.configureTestSessionHomedOn(&storage, 1, count, "unit-stale-many-live");
            const stale = try admitTestBash(&storage, &tmp, stale_session.slice(), "unit-stale-many-stale");
            const live = try admitTestBash(&storage, &tmp, live_session.slice(), "unit-stale-many-live");
            _ = try storage.settleActionAttempt(stale, .succeeded, "First Bash result.", .{});

            const result = settleActionUnit(&storage, .{ .binding = stale, .code = .succeeded, .result = .{ .value = .{ .text = "Late Bash result." } }, .faults = .{} });
            const other = settleActionUnit(&storage, .{ .binding = live, .code = .succeeded, .result = .{ .value = .{ .text = "Live Bash result." } }, .faults = .{} });
            try std.testing.expectError(error.StaleActionAttemptBinding, result);
            try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try other).outcome);
            try expectResolution(&storage, live.action_id, "succeeded", "Live Bash result.");
            try expectResolution(&storage, stale.action_id, "succeeded", "First Bash result.");
        }
    }.run);
}

test "stopped action in an action settlement unit settles as a session stop with the stop text" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try store_testing.configureTestSession(&storage, "unit-stop-one-config");
            const action = try admitTestBash(&storage, &tmp, session.slice(), "unit-stop-one");
            try stopSessionForTesting(&storage, "unit-stop-one-stop", session.slice());

            const result = settleActionUnit(&storage, .{ .binding = action, .code = .succeeded, .result = .{ .value = .{ .text = "The tool finished." } }, .faults = .{} });
            const settled = try result;
            try std.testing.expectEqual(ActionSettlement.Outcome.session_stop, settled.outcome);
            try std.testing.expect(!settled.kept);
            try expectResolution(&storage, action.action_id, "cancelled", "Cancelled by Session stop.");
        }
    }.run);
}

test "the offered-owner SQL agrees with Owner.offered over every owner" {
    try store_testing.forEachEngine(struct {
        const records = @import("../../tool_record.zig");
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            inline for (comptime std.enums.values(records.Owner)) |owner| {
                const expected: bool = switch (owner) {
                    .rui, .provider, .mcp, .app => true,
                    .imported => false,
                };
                try std.testing.expectEqual(expected, owner.offered());
                const probe = comptime "SELECT CASE WHEN " ++ records.sql.offered("'" ++ @tagName(owner) ++ "'") ++ " THEN 1 ELSE 0 END";
                try std.testing.expectEqual(@as(u64, @intFromBool(expected)), try store_testing.queryU64(&storage, probe, .{}));
            }
        }
    }.run);
}

test "EXR-68 runner SQL agrees with runnerOf over every owner and built-in name" {
    try store_testing.forEachEngine(struct {
        const records = @import("../../tool_record.zig");
        const Runner = records.Runner;
        const Case = struct { owner: records.Owner, name: []const u8 };
        const cases = blk: {
            var names: []const []const u8 = &.{};
            for (std.enums.values(records.Tool)) |tool| names = names ++ .{@tagName(tool)};
            names = names ++ .{ @import("../../built_in_tool.zig").clock_name, "not_a_built_in_tool" };
            var out: []const Case = &.{};
            for (std.enums.values(records.Owner)) |owner| {
                for (names) |name| out = out ++ .{Case{ .owner = owner, .name = name }};
            }
            break :blk out;
        };

        fn pinned(comptime entry: Case) Runner {
            return switch (entry.owner) {
                .mcp => .mcp,
                .provider => .provider,
                .app => .app,
                .imported => .imported,
                .rui => if (std.mem.eql(u8, entry.name, "bash")) .bash else if (std.mem.eql(u8, entry.name, "read_image")) .read_image else if (std.mem.eql(u8, entry.name, "watch_github")) .github_pr_watch else if (std.mem.eql(u8, entry.name, "timer")) .timer else if (std.mem.eql(u8, entry.name, "web_search")) .provider else if (std.mem.eql(u8, entry.name, "not_a_built_in_tool")) .bash else .core,
            };
        }

        fn expectSql(storage: *Store, comptime probe: []const u8, expected: u64) !void {
            try std.testing.expectEqual(expected, try store_testing.queryU64(storage, "SELECT " ++ probe, .{}));
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            inline for (cases) |entry| {
                const record: records.Record = .{ .name = entry.name, .owner = entry.owner };
                const expected = comptime pinned(entry);
                errdefer std.debug.print("runner SQL disagrees for owner {s} name {s}\n", .{ @tagName(entry.owner), entry.name });
                try std.testing.expectEqual(expected, records.runnerOf(&record));
                const owner = "'" ++ @tagName(entry.owner) ++ "'";
                const name = "'" ++ entry.name ++ "'";
                try expectSql(&storage, "(" ++ records.sql.runnerOf(owner, name) ++ ")='" ++ @tagName(expected) ++ "'", 1);
                try expectSql(&storage, "CASE WHEN " ++ records.sql.notDefaultTest(owner, name) ++ " THEN 1 ELSE 0 END", @intFromBool(expected != records.default_runner));
                try expectSql(&storage, "CASE WHEN (" ++ records.sql.runnerOf(owner, name) ++ ")<>'" ++ @tagName(Runner.app) ++ "' THEN 1 ELSE 0 END", @intFromBool(expected != .app));
                inline for (comptime std.enums.values(Runner)) |runner| {
                    try expectSql(&storage, "CASE WHEN " ++ records.sql.runnerTest(owner, name, runner) ++ " THEN 1 ELSE 0 END", @intFromBool(expected == runner));
                }
            }
        }
    }.run);
}

test "core tool table routes every built-in and promotion excludes the full core domain" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const records = @import("../../tool_record.zig");
            for (std.enums.values(records.Tool)) |tool| {
                errdefer std.debug.print("table routing failed for {s}\n", .{@tagName(tool)});
                const row = records.built_in_rows.get(tool);
                const expected: records.Runner = switch (tool) {
                    .bash => .bash,
                    .read_image => .read_image,
                    .watch_github => .github_pr_watch,
                    .timer => .timer,
                    .web_search => .provider,
                    else => .core,
                };
                try std.testing.expectEqual(expected, row.runner);
                try std.testing.expectEqual(expected, records.runnerOf(records.record(tool)));

                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                var command = try completeConfiguration("table-config", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
                command.configuration.tools = try .of(&.{@tagName(tool)});
                const configured = try storage.configure(&command, .{});
                try std.testing.expect(configured == .accepted);
                const session = configured.accepted.session;
                try submitTestMessage(&storage, &tmp, "table-input", "table-input", session.slice(), "call");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const arguments = switch (tool) {
                    .bash => "{\"cmd\":\"true\",\"description\":\"Run table check\"}",
                    .read_image => "{\"path\":\"image.png\"}",
                    .watch_github => "{\"url\":\"https://github.com/org/repo/pull/42\"}",
                    .timer => "{\"interval_minutes\":1,\"message\":\"Reminder\"}",
                    .message_agent => "{\"id\":\"zzzzzz\",\"text\":\"hi\"}",
                    .stop_action => "{\"action\":\"1\"}",
                    else => "{}",
                };
                var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
                defer encoded.deinit();
                try std.json.Stringify.value(arguments, .{}, &encoded.writer);
                const quoted = encoded.written();
                const calls = [_]TestingCall{.{
                    .item_id = "table-item",
                    .name = @tagName(tool),
                    .encoded_call_id = "table-call",
                    .decoded_call_id = "table-call",
                    .encoded_arguments = quoted[1 .. quoted.len - 1],
                    .decoded_arguments = arguments,
                }};
                try settleCallsForTesting(&storage, &tmp, binding, "table-calls", &calls);
                const core = try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true });
                const bash = try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{});
                const local = expected == .read_image or expected == .github_pr_watch or expected == .timer;
                try std.testing.expectEqual(expected == .core or local, core != null);
                try std.testing.expectEqual(expected == .bash, bash != null);
                if (local) {
                    switch (expected) {
                        inline .read_image, .github_pr_watch, .timer => |runner| {
                            const call = @field(core.?, @tagName(runner));
                            try std.testing.expectEqual(runner, call.runner);
                            try std.testing.expectEqualDeep(call, (try storage.nextAction(runner, .fromFree(1, false))).?);
                            const attempted = (try storage.admitActionAttempt(call, 1234, .{})).?.permit.binding;
                            try std.testing.expectEqual(binding.operation_id, attempted.parent_operation_id);
                            try std.testing.expectEqual(binding.turn_id, attempted.turn_id);
                            try std.testing.expect((try storage.nextCoreWork(.fromFree(1, false))) == null);
                        },
                        else => unreachable,
                    }
                } else if (core) |work| {
                    const call = work.action;
                    try std.testing.expectEqualStrings(@tagName(tool), @tagName(call.tool));
                    try std.testing.expectEqual(binding.operation_id, call.binding.parent_operation_id);
                    try std.testing.expectEqual(binding.turn_id, call.binding.turn_id);
                    try std.testing.expectEqualStrings(session.slice(), call.session.slice());
                    try std.testing.expectEqual(call.binding.action_id, (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action.binding.action_id);
                    var promotion = try NativePromotion.command(session.slice(), "core-promotion", call.binding.action_id);
                    const refused = storage.backgroundAction(.{ .command = &promotion }, .{});
                    try std.testing.expect(refused == .rejected and refused.rejected.code == .action_not_backgroundable);
                    const replay = storage.backgroundAction(.{ .command = &promotion }, .{});
                    try std.testing.expect(replay == .rejected and replay.rejected.replayed and replay.rejected.code == .action_not_backgroundable);
                    var stop = try completeSessionStop("core-stop", session.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    try promotion.key.set("stopped-core-promotion");
                    const stopped = storage.backgroundAction(.{ .command = &promotion }, .{});
                    try std.testing.expect(stopped == .rejected and stopped.rejected.code == .action_not_backgroundable);
                    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE background_position IS NOT NULL", .{}));
                }
                if (bash) |attempted| {
                    try std.testing.expectEqual(binding.operation_id, attempted.permit.binding.parent_operation_id);
                    try std.testing.expect((try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })) == null);
                    try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
                }
            }
        }
    }.run);
}

test "an authorized Action stopped before its Attempt is not admitted" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "authorized-stop");
            const action_id = try NativePromotion.propose(&storage, &tmp, session.slice());
            var allow: protocol.PermissionDecisionCommand = .{ .action_id = action_id, .decision = .allow_once };
            try allow.key.set("authorized-stop-allow");
            try allow.session.set(session.slice());
            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
            var stop = try completeSessionStop("authorized-stop-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
            var read: @import("../../action_read.zig").Read = undefined;
            try storage.readAction(&.{ .session = session, .action_id = action_id }, &read);
            try std.testing.expect(read.status != .pending);
        }
    }.run);
}

test "a stop cancels an unattempted core tool" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var command = try completeConfiguration("core-cancel-config", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            command.configuration.tools = try .of(&.{"read_transcript"});
            const configured = try storage.configure(&command, .{});
            try std.testing.expect(configured == .accepted);
            const session = configured.accepted.session;
            try submitTestMessage(&storage, &tmp, "core-cancel-input", "core-cancel-input", session.slice(), "call");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const calls = [_]TestingCall{.{ .item_id = "core-cancel-item", .name = "read_transcript", .encoded_call_id = "core-cancel-call", .decoded_call_id = "core-cancel-call", .encoded_arguments = "{}", .decoded_arguments = "{}" }};
            try settleCallsForTesting(&storage, &tmp, binding, "core-cancel-calls", &calls);
            const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            var stop = try completeSessionStop("core-cancel-stop", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expect((try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })) == null);
            var read: @import("../../action_read.zig").Read = undefined;
            try storage.readAction(&.{ .session = session, .action_id = action.binding.action_id }, &read);
            try std.testing.expectEqualStrings("cancelled", read.status.resolved.resolution.code.slice());
            try expectActionEvidence(&storage, session.slice(), action.binding.action_id, .unattempted, .{ .primary = .{ .cause = .interrupted, .effect = .excluded } });
        }
    }.run);
}

test "Bash proposals retain exact order permission provenance denial and stop terminality" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var storage_open = true;
            defer if (storage_open) storage.close() catch unreachable;

            const session = try configureTestSessionAsk(&storage, "action-config");
            try submitTestMessage(&storage, &tmp, "action-message", "action-message", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, binding, "action-metadata");

            const rows: protocol.ActivityPage.Kinds = .initMany(&.{ .user, .assistant, .tool_result, .hosted_call });
            const proposed = try store_core.activityPageForTesting(&storage, .{ .session = session, .direction = .backward, .kinds = rows });
            try std.testing.expectEqual(@as(usize, 1), proposed.count);
            try std.testing.expect(proposed.items[0].value == .user);

            const first_action_id = first: {
                const report_bytes = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
                defer std.testing.allocator.free(report_bytes);
                try std.testing.expect(std.mem.indexOf(u8, report_bytes, "\"work\":{\"state\":{\"kind\":\"approval\"") != null);
                const parsed = try std.json.parseFromSlice(TestingSessionReport, std.testing.allocator, report_bytes, .{ .ignore_unknown_fields = true });
                defer parsed.deinit();
                try std.testing.expectEqualStrings("2", parsed.value.actions.count);
                try std.testing.expectEqual(@as(usize, 2), parsed.value.actions.unresolved.len);
                const wire = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, report_bytes, .{});
                defer wire.deinit();
                const presentation = wire.value.object.get("actions").?.object.get("unresolved").?.array.items[0].object.get("presentation").?.object;
                try std.testing.expectEqualStrings("Run first command", presentation.get("line").?.object.get("before").?.string);
                try std.testing.expectEqualStrings("pending_permission", presentation.get("code").?.string);
                try std.testing.expect(presentation.get("publication_position").? == .null);
                const first = parsed.value.actions.unresolved[0];
                try std.testing.expectEqualStrings("0", first.call_ordinal);
                try std.testing.expectEqualStrings("1", first.permission_revision);
                break :first try std.fmt.parseInt(u64, first.action, 10);
            };
            try std.testing.expectError(error.ActionNotFound, storage.actionCallId(session.slice(), std.math.maxInt(u64)));
            try std.testing.expectError(error.ActionNotFound, storage.actionArguments(session.slice(), std.math.maxInt(u64)));
            try std.testing.expect(!storage.isFenced());
            try expectContent(&storage, try storage.actionCallId(session.slice(), first_action_id), "call\nA");
            try expectContent(&storage, try storage.actionArguments(session.slice(), first_action_id), "{\"description\":\"Run first command\",\"cmd\":\"one\",\"timeout_ms\":null}");

            var deny: protocol.PermissionDecisionCommand = .{ .action_id = first_action_id };
            try deny.key.set("deny-first");
            try deny.session.set(session.slice());
            const accepted = storage.decidePermission(&deny, .{});
            try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed);
            try std.testing.expectEqual(@as(usize, 1), (try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = rows })).count);
            try std.testing.expect(storage.decidePermission(&deny, .{}).accepted.replayed);
            try expectActionEvidence(&storage, session.slice(), first_action_id, .unattempted, .{ .primary = .{ .cause = .{ .tool = .denied }, .effect = .excluded } });
            deny.action_id += 1;
            try std.testing.expect(storage.decidePermission(&deny, .{}) == .conflict);

            var permission_update: wire_request.ConfigureCommand = .{};
            try permission_update.key.set("action-bypass");
            try permission_update.session.set(session.slice());
            permission_update.configuration.permission_mode.state = .value;
            try permission_update.configuration.permission_mode.value.set("bypass");
            try std.testing.expect(try storage.configure(&permission_update, .{}) == .accepted);
            const second_action_id = second: {
                const report_bytes = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
                defer std.testing.allocator.free(report_bytes);
                const parsed = try std.json.parseFromSlice(TestingSessionReport, std.testing.allocator, report_bytes, .{ .ignore_unknown_fields = true });
                defer parsed.deinit();
                try std.testing.expectEqual(@as(usize, 1), parsed.value.actions.unresolved.len);
                const wire = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, report_bytes, .{});
                defer wire.deinit();
                const resolved = wire.value.object.get("actions").?.object.get("resolved").?.array.items[0].object;
                try std.testing.expectEqualStrings("0", resolved.get("call_ordinal").?.string);
                const presentation = resolved.get("presentation").?.object;
                try std.testing.expectEqualStrings("Run first command", presentation.get("line").?.object.get("before").?.string);
                try std.testing.expectEqualStrings("denied", presentation.get("code").?.string);
                try std.testing.expectEqual(std.json.Value.null, std.meta.activeTag(presentation.get("publication_position").?));
                const second = parsed.value.actions.unresolved[0];
                try std.testing.expectEqualStrings("1", second.call_ordinal);
                try std.testing.expectEqualStrings("1", second.permission_revision);
                break :second try std.fmt.parseInt(u64, second.action, 10);
            };
            try expectContent(&storage, try storage.actionCallId(session.slice(), second_action_id), "call-B");
            try expectContent(&storage, try storage.actionArguments(session.slice(), second_action_id), "{\"description\":\"Run second command\",\"cmd\":\"two\",\"timeout_ms\":null}");

            var stop = try completeSessionStop("action-stop", session.slice());
            const action_stop = storage.stopSession(&stop, .{});
            try std.testing.expect(action_stop == .accepted);
            try std.testing.expectEqual(protocol.SessionStopCompletion.completed, action_stop.accepted.completion);
            const settled_page = try store_core.activityPageForTesting(&storage, .{ .session = session, .direction = .backward, .kinds = rows });
            try std.testing.expectEqual(@as(usize, 3), settled_page.count);
            try std.testing.expect(settled_page.items[0].value == .tool_result);
            try std.testing.expectEqual(settled_page.items[0].position, settled_page.items[1].position);
            try std.testing.expectEqual(@as(u64, 2), settled_page.items[0].ordinal);
            try std.testing.expectEqual(@as(u64, 1), settled_page.items[1].ordinal);
            const second_result = settled_page.items[0].value.tool_result.presentation;
            const first_result = settled_page.items[1].value.tool_result.presentation;
            try std.testing.expectEqualStrings("Run second command", second_result.line.?.words.slice());
            try std.testing.expectEqualStrings("Run first command", first_result.line.?.words.slice());
            try std.testing.expectEqual(protocol.ToolPresentation.Code.denied, first_result.code);
            for ([_]protocol.ToolPresentation{ second_result, first_result }, settled_page.items[0..2]) |result, item| try std.testing.expectEqual(item.position, result.publication_position.?);
            const activity = try store_core.activityPageForTesting(&storage, .{ .session = session, .direction = .backward });
            var results: usize = 0;
            for (activity.items[0..activity.count]) |item| if (item.value == .tool_result) {
                const p = item.value.tool_result.presentation;
                try std.testing.expectEqual(item.position, p.publication_position.?);
                try std.testing.expectEqualStrings(if (item.ordinal == 1) "Run first command" else "Run second command", p.line.?.words.slice());
                const result = item.value.tool_result;
                const call = for (activity.items[0..activity.count]) |other| {
                    if (other.position == result.call and other.value == .call) break other.value.call;
                } else return error.TestUnexpectedResult;
                try std.testing.expectEqual(item.ordinal - 1, call.call_ordinal);
                const input = result.input.value.text;
                try std.testing.expectEqual(call.fields[2].?.length, input.length);
                try std.testing.expectEqualSlices(u8, &call.fields[2].?.digest, &input.digest);
                var input_reader: ContentReader = undefined;
                input_reader.open(try storage.openActivityContent(&.{ .session = session, .position = result.call, .ordinal = 0 }));
                defer input_reader.close();
                var bytes: [128]u8 = undefined;
                const count = try input_reader.read(0, &bytes);
                try std.testing.expectEqualStrings(if (item.ordinal == 1) "{\"description\":\"Run first command\",\"cmd\":\"one\",\"timeout_ms\":null}" else "{\"description\":\"Run second command\",\"cmd\":\"two\",\"timeout_ms\":null}", bytes[0..count]);
                results += 1;
            };
            try std.testing.expectEqual(@as(usize, 2), results);
            var result_reader: ContentReader = undefined;
            result_reader.open(try storage.openActivityContent(&.{
                .session = session,
                .position = settled_page.items[0].position,
                .ordinal = 2,
            }));
            result_reader.close();
            var stale: protocol.PermissionDecisionCommand = .{ .action_id = second_action_id };
            try stale.key.set("stale-denial");
            try stale.session.set(session.slice());
            stale.decision = .allow_once;
            const rejected = storage.decidePermission(&stale, .{});
            try std.testing.expect(rejected == .rejected);
            try std.testing.expectEqual(protocol.PermissionDecisionRejection.action_not_pending, rejected.rejected.code);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NULL", .{}));

            const full_bytes = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
            defer std.testing.allocator.free(full_bytes);
            var full = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, full_bytes, .{});
            defer full.deinit();
            const decisions = full.value.object.get("full").?.object.get("permission_decisions").?.array.items;
            try std.testing.expectEqual(@as(usize, 2), decisions.len);
            try std.testing.expectEqualStrings("deny", decisions[0].object.get("decision").?.string);
            try std.testing.expectEqualStrings("accepted", decisions[0].object.get("status").?.string);
            try std.testing.expectEqualStrings("allow_once", decisions[1].object.get("decision").?.string);
            try std.testing.expectEqualStrings("rejected", decisions[1].object.get("status").?.string);

            try submitTestMessage(&storage, &tmp, "bypass-message", "bypass-message", session.slice(), "bypass proposal");
            const bypass_binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, bypass_binding, "bypass-metadata");
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE authorized=1 AND permission_revision=1", .{}));
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE authorized=1 AND permission_revision=2 AND resolution_code IS NULL", .{}));

            try storage.close();
            storage_open = false;
            var reopened: Store = undefined;
            try store_testing.testingStore(case, &reopened, &tmp, std.testing.io);
            defer reopened.close() catch unreachable;
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&reopened, "SELECT count(*) FROM action_operation WHERE authorized=1 AND permission_revision=2 AND resolution_code IS NULL", .{}));
            const recovered_bytes = try testingSessionReport(&reopened, &tmp, session.slice(), 1024 * 1024);
            defer std.testing.allocator.free(recovered_bytes);
            const recovered = try std.json.parseFromSlice(TestingSessionReport, std.testing.allocator, recovered_bytes, .{ .ignore_unknown_fields = true });
            defer recovered.deinit();
            try std.testing.expectEqual(@as(usize, 2), recovered.value.actions.unresolved.len);
            for (recovered.value.actions.unresolved) |action| {
                try std.testing.expectEqualStrings("bypass", action.authorization);
                try std.testing.expectEqualStrings("2", action.permission_revision);
            }
        }
    }.run);
}

test "Action admission never visits an Action waiting for permission, in rounds" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var rounds: [2]u16 = undefined;
            for (&rounds, 0..) |*cost, pass| {
                var name_buffer: [32]u8 = undefined;
                const session = try configureTestSessionAsk(&storage, try std.fmt.bufPrint(&name_buffer, "waiting-config-{d}", .{pass}));
                var message_buffer: [32]u8 = undefined;
                const message = try std.fmt.bufPrint(&message_buffer, "waiting-message-{d}", .{pass});
                try submitTestMessage(&storage, &tmp, message, message, session.slice(), "propose");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                var metadata_buffer: [32]u8 = undefined;
                try settleTwoActionsForTesting(&storage, &tmp, binding, try std.fmt.bufPrint(&metadata_buffer, "waiting-metadata-{d}", .{pass}));
                const counter = TwinRounds.start(&storage);
                try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})) == null);
                cost.* = counter.taken();
            }
            try std.testing.expectEqual(@as(u64, 4), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE authorized=0 AND resolution_code IS NULL", .{}));
            try std.testing.expectEqual(rounds[0], rounds[1]);
        }
    }.run);
}

test "a ready call whose arguments a database team deleted fails, not run, for every runner, and private arguments are never run" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const records = comptime testingHostToolRecords(&.{
                .{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a docs page.", .input_schema = "{\"type\":\"object\"}" },
            });
            const digests = comptime blk: {
                @setEvalBranchQuota(1_000_000);
                var out: [records.len][32]u8 = undefined;
                for (&records, &out) |*record, *digest| digest.* = tool_defs.recordDigest(record);
                break :blk out;
            };
            const host_tool_set: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };
            inline for (.{ .core, .bash, .mcp, .read_image, .github_pr_watch, .timer }) |runner| for ([_]bool{ false, true }) |private| {
                damaged(case, &host_tool_set, runner, private) catch |err| {
                    std.debug.print("{s} private={}\n", .{ @tagName(runner), private });
                    return err;
                };
            };
        }

        fn damaged(case: *store_testing.Case, host_tool_set: *const tool_defs.HostToolSet, comptime runner: tool_defs.Runner, private: bool) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = host_tool_set });
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var configure = try completeConfiguration("gone-arguments", "", workspace, "model-a");
            const tool = switch (runner) {
                .core => "read_transcript",
                .bash => "bash",
                .mcp => "fetch_page",
                .read_image => "read_image",
                .github_pr_watch => "watch_github",
                .timer => "timer",
                else => unreachable,
            };
            const arguments_text = switch (runner) {
                .bash => "{\"cmd\":\"printf gone\",\"description\":\"Print gone\",\"timeout_ms\":5678}",
                .read_image => "{\"path\":\"./image.png\"}",
                .github_pr_watch => "{\"url\":\"https://github.com/org/repo/pull/42\"}",
                .timer => "{\"interval_minutes\":1,\"message\":\"Reminder\"}",
                else => "{\"gone\":true}",
            };
            const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments_text, .{});
            defer std.testing.allocator.free(encoded);
            configure.configuration.tools = try .of(&.{tool});
            configure.configuration.permission_mode.state = .value;
            try configure.configuration.permission_mode.value.set("bypass");
            const configured = try storage.configure(&configure, .{});
            try std.testing.expect(configured == .accepted);
            const session = configured.accepted.session;
            try submitTestMessage(&storage, &tmp, "gone-arguments-input", "gone-arguments-message", session.slice(), "call a tool");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, model, "gone-arguments-calls", &.{
                .{ .item_id = "gone-arguments-item", .name = tool, .encoded_call_id = "gone-arguments-call", .decoded_call_id = "gone-arguments-call", .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = arguments_text },
            });
            const action = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{model.operation_id});
            const arguments = try store_testing.queryU64(&storage, "SELECT arguments_content_id FROM model_output_item WHERE operation_id=?1 AND call_ordinal IS NOT NULL", .{model.operation_id});
            const capacity: action_domain.Capacity = .{ .free_credit = .one, .mcp_open = true };
            if (private) {
                try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{arguments});
                if (runner == .core) {
                    try std.testing.expectError(error.CorruptStore, storage.nextCoreWork(capacity));
                } else {
                    if (runner != .bash) try std.testing.expect(try storage.nextCoreWork(capacity) != null);
                    var input: action_domain.ActionExecutionInput = undefined;
                    if (runner == .bash) {
                        try std.testing.expect(try storage.admitNextBash(capacity, 1234, .{}, &input) == null);
                    } else {
                        const selected = (try storage.nextAction(runner, capacity)).?;
                        const binding = (try storage.admitActionAttempt(selected, 1234, .{})).?.permit.binding;
                        try std.testing.expectError(error.CorruptStore, storage.readActionExecutionInput(runner, binding, &input));
                    }
                }
                try std.testing.expectEqual(runner != .bash, storage.isFenced());
                return;
            }
            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{arguments});
            const selected = (try storage.nextCoreWork(capacity)).?.unavailable_arguments;
            try std.testing.expectEqual(action, selected.action_id);
            try std.testing.expectEqual(runner, selected.runner);
            if (runner != .core) try std.testing.expect(try storage.nextAction(runner, capacity) == null);
            try std.testing.expect(try storage.admitNextActionAttempt(capacity, 1234, .{}) == null);
            try storage.resolveAction(selected, .spawn_failed, action_domain.unavailable_arguments_text, .{});
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id " ++
                "WHERE a.action_id=?1 AND a.attempt_ordinal=0 AND a.resolution_code='spawn_failed' AND c.byte_length=?2", .{ action, @as(u64, action_domain.unavailable_arguments_text.len) }));
            try std.testing.expect(try storage.nextCoreWork(capacity) == null);
            try std.testing.expect((try storage.admitModelAttempt(.tool_continuation, .{})) != null);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "runner action seam covers selection admission input settlement stop and recovery" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const records = comptime testingHostToolRecords(&.{
                .{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a docs page.", .input_schema = "{\"type\":\"object\"}" },
            });
            const digests = comptime blk: {
                @setEvalBranchQuota(1_000_000);
                var out: [records.len][32]u8 = undefined;
                for (&records, &out) |*record, *digest| digest.* = tool_defs.recordDigest(record);
                break :blk out;
            };
            const host_tool_set: tool_defs.HostToolSet = .{ .records = &records, .digests = &digests };
            const attempts: u64 = if (case.rerun) 2 else 1;
            inline for (.{ .bash, .mcp, .read_image, .github_pr_watch, .timer }) |runner| {
                for (0..4) |scenario| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
                    defer storage.close() catch unreachable;
                    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                    var configure = try completeConfiguration("runner-seam", "", workspace, "model-a");
                    const tool = switch (runner) {
                        .bash => "bash",
                        .mcp => "fetch_page",
                        .read_image => "read_image",
                        .github_pr_watch => "watch_github",
                        .timer => "timer",
                        else => unreachable,
                    };
                    const arguments = switch (runner) {
                        .bash => "{\"cmd\":\"printf seam\",\"description\":\"Print seam\",\"timeout_ms\":5678}",
                        .read_image => "{\"path\":\"./image.png\"}",
                        .github_pr_watch => "{\"url\":\"https://github.com/org/repo/pull/42\"}",
                        .timer => "{\"interval_minutes\":1,\"message\":\"Reminder\"}",
                        else => "{}",
                    };
                    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments, .{});
                    defer std.testing.allocator.free(encoded);
                    configure.configuration.tools = try .of(&.{tool});
                    configure.configuration.permission_mode.state = .value;
                    try configure.configuration.permission_mode.value.set("bypass");
                    configure.configuration.metadata = try shared_fixtures.testingBytesContent(&tmp, "seam-metadata", "{\"drift/map\":\"1234\"}");
                    defer configure.removeTemporaryContent(std.testing.io) catch unreachable;
                    const configured = try storage.configure(&configure, .{});
                    try std.testing.expect(configured == .accepted);
                    const session = configured.accepted.session;
                    try submitTestMessage(&storage, &tmp, "seam-input", "seam-message", session.slice(), "exercise runner seam");
                    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try settleCallsForTesting(&storage, &tmp, model, "seam-calls", &.{
                        .{ .item_id = "seam-item", .name = tool, .encoded_call_id = "seam-call", .decoded_call_id = "seam-call", .encoded_arguments = encoded[1 .. encoded.len - 1], .decoded_arguments = arguments },
                    });
                    var moved: wire_request.ConfigureCommand = .{};
                    try moved.key.set("seam-metadata-moved");
                    try moved.session.set(session.slice());
                    moved.configuration.metadata = try shared_fixtures.testingBytesContent(&tmp, "seam-metadata-moved", "{\"drift/map\":\"5678\"}");
                    defer moved.removeTemporaryContent(std.testing.io) catch unreachable;
                    try std.testing.expect(try storage.configure(&moved, .{}) == .accepted);
                    const selection_rounds = storage.testing_content_work.rounds;
                    const selected = (try storage.nextAction(runner, .{ .free_credit = .one, .mcp_open = true })).?;
                    if (runner == .bash) try std.testing.expectEqual(selection_rounds + 1, storage.testing_content_work.rounds);
                    inline for (.{ .bash, .mcp, .read_image, .github_pr_watch, .timer }) |other| {
                        if (runner != other) {
                            var wrong = selected;
                            wrong.runner = other;
                            try std.testing.expect((try storage.admitActionAttempt(wrong, 1234, .{})) == null);
                            try storage.resolveAction(wrong, .spawn_failed, "Wrong runner must not resolve.", .{});
                        }
                    }
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND attempt_ordinal=0 AND resolution_code IS NULL", .{selected.action_id}));
                    try std.testing.expectEqual(runner, selected.runner);
                    try std.testing.expectEqual(selected.action_id, (try storage.nextAction(runner, .{ .free_credit = .one, .mcp_open = true })).?.action_id);
                    if (runner == .mcp) try std.testing.expectEqualStrings("docs", selected.server.slice());
                    const expected_code: []const u8 = switch (scenario) {
                        0 => "succeeded",
                        1 => "cancelled",
                        2 => "indeterminate",
                        else => "spawn_failed",
                    };
                    const expected_text: []const u8 = switch (scenario) {
                        0 => "Runner seam succeeded.",
                        1 => "Cancelled by Session stop.",
                        2 => switch (runner) {
                            .bash => "Bash outcome is indeterminate after Host recovery; the command was not replayed.",
                            .mcp => "Outcome unknown: the Host stopped while this MCP call was running; it was not retried.",
                            .read_image => "The Host stopped before saving this image read result. The read may have completed; it was not automatically repeated.",
                            .github_pr_watch => "The Host stopped during this GitHub watch. The watch was not automatically repeated.",
                            .timer => "The Host stopped while this timer was running. The timer was not automatically restarted.",
                            else => unreachable,
                        },
                        else => "Runner seam rejected before execution.",
                    };
                    if (scenario == 1) {
                        var stop = try completeSessionStop("seam-stop", session.slice());
                        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                        try std.testing.expect((try storage.admitActionAttempt(selected, 1234, .{})) == null);
                        try storage.resolveAction(selected, .spawn_failed, "Stale stop selection must not resolve.", .{});
                    } else if (scenario == 3) {
                        const resolve_rounds = storage.testing_content_work.rounds;
                        try storage.resolveAction(selected, .spawn_failed, expected_text, .{});
                        if (runner == .bash) try std.testing.expectEqual(resolve_rounds + 2 * attempts, storage.testing_content_work.rounds);
                    } else {
                        if (runner == .bash) _ = try storage.dispatchWork(false, .{ .free_credit = .one, .mcp_open = true });
                        const admission_rounds = storage.testing_content_work.rounds;
                        var input: action_domain.ActionExecutionInput = undefined;
                        const binding = if (runner == .bash)
                            (try storage.admitNextBash(.{ .free_credit = .one, .mcp_open = true }, 1234, .{}, &input)).?.permit.binding
                        else
                            (try storage.admitActionAttempt(selected, 1234, .{})).?.permit.binding;
                        const redo_finds_oldest_bash: u64 = @intFromBool(case.rerun);
                        if (runner == .bash) try std.testing.expectEqual(admission_rounds + attempts * shared_fixtures.round_budgets.get(.admitBash) + redo_finds_oldest_bash, storage.testing_content_work.rounds);
                        try std.testing.expectEqual(selected.action_id, binding.action_id);
                        if (runner != .bash) try storage.readActionExecutionInput(runner, binding, &input);
                        try std.testing.expectEqualDeep(binding, input.binding);
                        try std.testing.expectEqualStrings(session.slice(), input.session.slice());
                        try std.testing.expectEqual(@as(usize, 32), input.sender_handle.slice().len);
                        try std.testing.expectEqual(@as(u64, if (runner == .bash) 5678 else 1234), input.timeout_ms);
                        try std.testing.expectEqual(@as(u64, arguments.len), input.arguments.length);
                        try std.testing.expectEqualSlices(u8, &protocol.contentDigest(arguments), &input.arguments.digest);
                        inline for (.{ .mcp, .read_image, .github_pr_watch, .timer }) |other| {
                            var other_input: action_domain.ActionExecutionInput = undefined;
                            if (runner != other) try std.testing.expectError(error.StaleActionAttemptBinding, storage.readActionExecutionInput(other, binding, &other_input));
                        }
                        if (runner != .bash) try storage.readActionExecutionInput(runner, binding, &input);
                        if (runner == .bash) {
                            try std.testing.expectEqualStrings(workspace, input.runner.bash.workspace.slice());
                        } else if (runner == .read_image) {
                            try std.testing.expectEqualStrings(workspace, input.runner.read_image.workspace.slice());
                        } else if (runner == .github_pr_watch or runner == .timer) {
                            try std.testing.expectEqualStrings(workspace, @field(input.runner, @tagName(runner)).workspace.slice());
                        } else {
                            try std.testing.expect(input.runner.mcp.parent == null);
                            try std.testing.expectEqualStrings(session.slice(), input.runner.mcp.root.slice());
                            try std.testing.expectEqualStrings("fetch_page", input.runner.mcp.name.slice());
                            try std.testing.expectEqualStrings("docs", input.runner.mcp.server.slice());
                            try std.testing.expectEqualSlices(u8, &protocol.contentDigest("{\"type\":\"object\"}"), &input.runner.mcp.input_schema.?.digest);
                            try std.testing.expectEqualSlices(u8, &protocol.contentDigest("{\"drift/map\":\"1234\"}"), &input.runner.mcp.metadata.?.digest);
                            const schema = input.runner.mcp.input_schema.?.digest;
                            if (storage.kind() == .mysql) try store_testing.withoutForeignKeys(&storage, "UPDATE content SET head=NULL WHERE digest=?1", .{store_testing.Blob{ .bytes = &schema }});
                            try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE digest=?1", .{store_testing.Blob{ .bytes = &schema }});
                            try storage.readActionExecutionInput(runner, binding, &input);
                            try std.testing.expectEqual(null, input.runner.mcp.input_schema);
                            try std.testing.expectEqualStrings("fetch_page", input.runner.mcp.name.slice());
                        }
                        if (scenario == 0) {
                            try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try storage.settleActionAttempt(binding, .succeeded, expected_text, .{})).outcome);
                        } else {
                            try std.testing.expect(try storage.recoverOneUncertainAction(ActiveOperationFilter.empty()));
                        }
                    }
                    try storage.resolveAction(selected, .spawn_failed, "Repeated resolution must not replace the result.", .{});
                    try std.testing.expect((try storage.nextAction(runner, .{ .free_credit = .one, .mcp_open = true })) == null);
                    try std.testing.expect((try storage.admitActionAttempt(selected, 1234, .{})) == null);
                    try std.testing.expect(!try storage.recoverOneUncertainAction(ActiveOperationFilter.empty()));
                    try std.testing.expectEqual(@as(u64, if (scenario == 0 or scenario == 2) 1 else 0), try store_testing.queryU64(&storage, "SELECT attempt_ordinal FROM action_operation WHERE action_id=?1", .{selected.action_id}));
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code=?2 AND c.digest=?3", .{ selected.action_id, expected_code, store_testing.Blob{ .bytes = &protocol.contentDigest(expected_text) } }));
                    const report = try testingSessionReportWithProfile(&storage, &tmp, session.slice(), 1024 * 1024, .full);
                    defer std.testing.allocator.free(report);
                    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, report, .{});
                    defer parsed.deinit();
                    const actions = parsed.value.object.get("full").?.object.get("actions").?.array.items;
                    try std.testing.expectEqual(@as(usize, 1), actions.len);
                    try std.testing.expectEqualStrings(expected_code, actions[0].object.get("resolution").?.string);
                    try std.testing.expectEqualStrings(expected_text, actions[0].object.get("result").?.object.get("text").?.string);
                }
            }
        }
    }.run);
}

test "PRW-60 a settled watch call is selected only as a watch and reads its raw arguments" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const arguments = "{\"url\":\"https://github.com/org/repo/pull/42\",\"account\":\"octocat\"}";
            for ([_]enum { recovered, stopped }{ .recovered, .stopped }) |ending| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                var configure = try completeConfiguration("watch-select", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
                configure.configuration.tools = try .of(&.{"watch_github"});
                const configured = try storage.configure(&configure, .{});
                try std.testing.expect(configured == .accepted);
                const session = configured.accepted.session;
                try submitTestMessage(&storage, &tmp, "watch-input", "watch-message", session.slice(), "watch");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCallsForTesting(&storage, &tmp, model, "watch-calls", &.{
                    .{ .item_id = "watch-item", .name = "watch_github", .encoded_call_id = "watch-call", .decoded_call_id = "watch-call", .encoded_arguments = "{\\\"url\\\":\\\"https://github.com/org/repo/pull/42\\\",\\\"account\\\":\\\"octocat\\\"}", .decoded_arguments = arguments },
                });
                const capacity: action_domain.Capacity = .{ .free_credit = .one, .mcp_open = true };
                try std.testing.expect((try storage.nextAction(.bash, capacity)) == null);
                try std.testing.expect((try storage.nextAction(.mcp, capacity)) == null);
                try std.testing.expect((try storage.nextAction(.read_image, capacity)) == null);
                try std.testing.expect((try storage.nextCoreWork(.{ .free_credit = .none, .mcp_open = true })) == null);
                try std.testing.expect((try storage.admitNextActionAttempt(capacity, 300_000, .{})) == null);
                try std.testing.expect((try storage.nextAction(.github_pr_watch, .{ .free_credit = .none, .mcp_open = true })) == null);
                const selected = (try storage.nextAction(.github_pr_watch, capacity)).?;
                const lane = (try storage.nextCoreWork(capacity)).?;
                try std.testing.expectEqual(selected.action_id, lane.github_pr_watch.action_id);
                try std.testing.expectEqual(tool_defs.Runner.github_pr_watch, lane.github_pr_watch.runner);
                try std.testing.expectEqual(tool_defs.Runner.github_pr_watch, selected.runner);
                const binding = (try storage.admitActionAttempt(selected, 1234, .{})).?.permit.binding;
                var input: action_domain.ActionExecutionInput = undefined;
                try storage.readActionExecutionInput(.github_pr_watch, binding, &input);
                try std.testing.expectEqual(@as(u64, arguments.len), input.arguments.length);
                try std.testing.expectEqualSlices(u8, &protocol.contentDigest(arguments), &input.arguments.digest);
                try std.testing.expectError(error.StaleActionAttemptBinding, storage.readActionExecutionInput(.read_image, binding, &input));
                try std.testing.expect((try storage.nextAction(.github_pr_watch, capacity)) == null);
                try std.testing.expect((try storage.nextCoreWork(capacity)) == null);
                const text: []const u8 = switch (ending) {
                    .recovered => "The Host stopped during this GitHub watch. The watch was not automatically repeated.",
                    .stopped => "Stopped before this GitHub watch completed.",
                };
                const code: []const u8 = if (ending == .recovered) "indeterminate" else "cancelled";
                switch (ending) {
                    .recovered => try std.testing.expect(try storage.recoverOneUncertainAction(ActiveOperationFilter.empty())),
                    .stopped => {
                        var stop = try completeSessionStop("watch-stop", session.slice());
                        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                        const late: Store.AttemptResult = .{ .value = .{ .text = "Watch finished." }, .evidence = .{ .primary = .{ .cause = .{ .tool = .capture }, .effect = .possible }, .capture = .failed } };
                        try std.testing.expectEqual(ActionSettlement.Outcome.session_stop, (try storage.settleActionAttemptResult(binding, .storage_failed, late, .{})).outcome);
                        try expectActionEvidence(&storage, session.slice(), binding.action_id, .attempted, .{ .primary = .{ .cause = .interrupted, .effect = .possible } });
                    },
                }
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code=?2 AND c.digest=?3", .{ selected.action_id, code, store_testing.Blob{ .bytes = &protocol.contentDigest(text) } }));
            }
        }
    }.run);
}

test "read_image exact permission frozen workspace capacity background and stop share the Action owner" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |background| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                var opened = true;
                defer if (opened) storage.close() catch unreachable;
                var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
                const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
                var configure = try completeConfiguration("image-permission", "", workspace, "model-a");
                configure.configuration.tools = try .of(&.{"read_image"});
                try configure.configuration.permission_mode.value.set("ask");
                const configured = try storage.configure(&configure, .{});
                try std.testing.expect(configured == .accepted);
                const session = configured.accepted.session;
                try submitTestMessage(&storage, &tmp, "image-input", "image-message", session.slice(), "inspect");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCallsForTesting(&storage, &tmp, model, "image-calls", &.{
                    .{ .item_id = "image-item", .name = "read_image", .encoded_call_id = "image-call", .decoded_call_id = "image-call", .encoded_arguments = "{\\\"path\\\":\\\"missing.png\\\"}", .decoded_arguments = "{\"path\":\"missing.png\"}" },
                });
                const action_id = try store_testing.queryU64(&storage, "SELECT action_id FROM action_operation", .{});
                const forged: action_domain.ReadyAction = .{ .session = model.session, .action_id = action_id, .runner = .read_image };
                try std.testing.expect((try storage.nextAction(.read_image, .fromFree(1, false))) == null);
                try std.testing.expect((try storage.nextAction(.bash, .fromFree(1, false))) == null);
                try std.testing.expect((try storage.admitActionAttempt(forged, 1234, .{})) == null);
                const unattempted: action_domain.ActionAttemptBinding = .{ .session = model.session, .action_id = action_id, .parent_operation_id = model.operation_id, .turn_id = model.turn_id };
                var input: action_domain.ActionExecutionInput = undefined;
                try std.testing.expectError(error.StaleActionAttemptBinding, storage.readActionExecutionInput(.read_image, unattempted, &input));
                var allow: protocol.PermissionDecisionCommand = .{ .action_id = action_id, .decision = .allow_once };
                try allow.key.set("image-allow");
                try allow.session.set(session.slice());
                try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
                if (background) {
                    var promotion: @import("../../command_input.zig").ActionBackgroundCommand = .{ .action_id = action_id };
                    try promotion.key.set("image-background");
                    try promotion.session.set(session.slice());
                    try std.testing.expect(storage.backgroundAction(.{ .command = &promotion }, .{}) == .accepted);
                }
                var patch: wire_request.ConfigureCommand = .{};
                try patch.key.set("image-workspace-change");
                try patch.session.set(session.slice());
                patch.configuration.workspace.state = .value;
                try patch.configuration.workspace.value.set("/");
                const refused_workspace = try storage.configure(&patch, .{});
                try std.testing.expect(refused_workspace == .rejected and refused_workspace.rejected.code == .workspace_is_immutable);
                var update: wire_request.ConfigureCommand = .{};
                try update.key.set("image-config-change");
                try update.session.set(session.slice());
                update.configuration.tools = try .of(&.{});
                update.configuration.permission_mode.state = .value;
                try update.configuration.permission_mode.value.set("bypass");
                try std.testing.expect((try storage.configure(&update, .{})) == .accepted);
                try storage.close();
                opened = false;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                opened = true;
                try std.testing.expect(storage.decidePermission(&allow, .{}).accepted.replayed);
                for ([_]bool{ false, true }) |mcp_open| {
                    try std.testing.expect((try storage.nextAction(.read_image, .fromFree(0, mcp_open))) == null);
                    try std.testing.expect((try storage.nextCoreWork(.fromFree(0, mcp_open))) == null);
                    const blocked = try storage.dispatchWork(false, .fromFree(0, mcp_open));
                    try std.testing.expect(!blocked.mcp and !blocked.bash and !blocked.core);
                    const ready = (try storage.nextAction(.read_image, .fromFree(1, mcp_open))).?;
                    try std.testing.expectEqual(action_id, ready.action_id);
                    try std.testing.expectEqual(background, ready.background);
                    try std.testing.expectEqualDeep(action_domain.ReadyAction{ .session = model.session, .action_id = action_id, .runner = .read_image, .background = background }, (try storage.nextCoreWork(.fromFree(1, mcp_open))).?.read_image);
                    const work = try storage.dispatchWork(false, .fromFree(1, mcp_open));
                    try std.testing.expect(work.mcp and !work.bash and !work.core);
                    try std.testing.expect((try storage.admitNextActionAttempt(.fromFree(1, mcp_open), 1234, .{})) == null);
                }
                const selected = (try storage.nextAction(.read_image, .fromFree(1, false))).?;
                const binding = (try storage.admitActionAttempt(selected, 1234, .{})).?.permit.binding;
                try storage.readActionExecutionInput(.read_image, binding, &input);
                try std.testing.expectEqualStrings(workspace, input.runner.read_image.workspace.slice());
                var wrong = binding;
                wrong.turn_id += 1;
                try std.testing.expectError(error.StaleActionAttemptBinding, storage.readActionExecutionInput(.read_image, wrong, &input));
                wrong = binding;
                wrong.parent_operation_id += 1;
                try std.testing.expectError(error.StaleActionAttemptBinding, storage.readActionExecutionInput(.read_image, wrong, &input));
                try std.testing.expect((try storage.admitActionAttempt(selected, 1234, .{})) == null);
                var stop = try completeSessionStop("image-stop", session.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                try std.testing.expectEqual(ActionSettlement.Outcome.session_stop, (try storage.settleActionAttempt(binding, .succeeded, "Image read finished.", .{})).outcome);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN content c ON c.content_id=a.resolution_content_id WHERE a.action_id=?1 AND a.resolution_code='cancelled' AND c.digest=?2", .{ action_id, store_testing.Blob{ .bytes = &protocol.contentDigest("Stopped before this image read completed.") } }));
                try std.testing.expectError(error.StaleActionAttemptBinding, storage.readActionExecutionInput(.read_image, binding, &input));
            }
        }
    }.run);
}

test "Action read covers permission queue attempt and immutable final paging" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const status = @import("../../action_read.zig");
            const repeats = status.window_bytes / 3 + 3;
            const large = "a" ++ @as([3 * repeats]u8, @bitCast(@as([repeats][3]u8, @splat("雪".*))));
            for ([_][]const u8{ "done", large }) |bytes| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSessionAsk(&storage, "read-session");
                const other = try configureTestSessionAsk(&storage, "other-session");
                try submitTestMessage(&storage, &tmp, "read-input", "read-message", session.slice(), "propose");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleTwoActionsForTesting(&storage, &tmp, model, "read-calls");
                const action = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation", .{});
                const sibling = try store_testing.queryU64(&storage, "SELECT max(action_id) FROM action_operation", .{});
                var result: status.Read = undefined;
                var deny: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = sibling, .decision = .deny };
                try deny.key.set("read-deny");
                try std.testing.expect(storage.decidePermission(&deny, .{}) == .accepted);
                try NativePromotion.expectCount(&storage, &tmp, session.slice(), "2");
                try storage.readAction(&.{ .session = session, .action_id = sibling }, &result);
                try std.testing.expect(result.status == .resolved);
                try std.testing.expectEqualStrings("denied", result.status.resolved.resolution.code.slice());
                const request: status.Request = .{ .session = session, .action_id = action };
                try storage.readAction(&request, &result);
                try std.testing.expect(result.status == .pending and result.status.pending == .waiting_approval);
                try std.testing.expectError(error.ActionNotFound, storage.readAction(&.{ .session = other, .action_id = action }, &result));
                try std.testing.expectError(error.ActionNotFound, storage.readAction(&.{ .session = session, .action_id = 0 }, &result));
                try std.testing.expectError(error.ActionNotFound, storage.readAction(&.{ .session = session, .action_id = std.math.maxInt(i64) }, &result));
                try std.testing.expectError(error.InvalidCursor, storage.readAction(&.{ .session = session, .action_id = action, .offset = 1 }, &result));
                var allow: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = action, .decision = .allow_once };
                try allow.key.set("read-allow");
                try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
                try storage.readAction(&request, &result);
                try std.testing.expect(result.status == .pending and result.status.pending == .queued);
                const binding = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 30_000, .{})).?.permit.binding;
                try storage.readAction(&request, &result);
                try std.testing.expect(result.status == .pending and result.status.pending == .attempted);
                try std.testing.expectError(error.InvalidActionResult, storage.settleActionAttempt(binding, .succeeded, "", .{}));
                try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try storage.settleActionAttempt(binding, .succeeded, bytes, .{})).outcome);
                try NativePromotion.expectCount(&storage, &tmp, session.slice(), "2");
                try storage.readAction(&request, &result);
                try std.testing.expect(result.status == .resolved);
                const first = result.status.resolved;
                try std.testing.expectEqualStrings("succeeded", first.resolution.code.slice());
                try std.testing.expectEqual(bytes.len, first.resolution.content.value.text.length);
                try std.testing.expectEqualSlices(u8, &protocol.contentDigest(bytes), &first.resolution.content.value.text.digest);
                try std.testing.expectEqualSlices(u8, bytes[0..first.window.next], first.window.text.slice());
                try std.testing.expect(first.window.more == (bytes.len > status.window_bytes));
                try std.testing.expect(std.unicode.utf8ValidateSlice(first.window.text.slice()));
                if (first.window.more) {
                    try std.testing.expectError(error.InvalidCursor, storage.readAction(&.{ .session = session, .action_id = action, .offset = 2 }, &result));
                    try storage.readAction(&.{ .session = session, .action_id = action, .offset = first.window.next }, &result);
                    try std.testing.expect(!result.status.resolved.window.more);
                    try std.testing.expectEqualSlices(u8, bytes[first.window.next..], result.status.resolved.window.text.slice());
                }
                try storage.readAction(&.{ .session = session, .action_id = action, .offset = bytes.len }, &result);
                try std.testing.expectEqualStrings("", result.status.resolved.window.text.slice());
                try std.testing.expect(!result.status.resolved.window.more);
                try std.testing.expectError(error.InvalidCursor, storage.readAction(&.{ .session = session, .action_id = action, .offset = bytes.len + 1 }, &result));
                try storage.readAction(&request, &result);
                try std.testing.expectEqualDeep(first, result.status.resolved);
                try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 30_000, .{})) == null);
            }
        }
    }.run);
}

const NativePromotion = struct {
    fn expectCount(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, expected: []const u8) !void {
        const bytes = try testingSessionReport(storage, tmp, session, 1024 * 1024);
        defer std.testing.allocator.free(bytes);
        const report = try std.json.parseFromSlice(TestingSessionReport, std.testing.allocator, bytes, .{ .ignore_unknown_fields = true });
        defer report.deinit();
        try std.testing.expectEqualStrings(expected, report.value.actions.count);
    }

    fn uncoveredBytes(storage: *Store, session: []const u8, covered: u64) !u64 {
        const admission = @import("../domain/model_admission.zig");
        const Query = admission.compaction_failures[3][0];
        const entry = try store_core.enter(storage.testingLane(), .none);
        defer entry.release();
        var access: @import("../domain/reads.zig").ReadAccess = .open(&entry);
        defer access.deinit();
        var row: Query.Result = undefined;
        access.read(Query, .{ .session = session, .covered = covered, .frontier = 0, .results = 0 }, &row);
        try entry.finish(store_core.Ordinary.none, access.run());
        return row.uncovered_bytes orelse return error.TestUnexpectedResult;
    }

    fn propose(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8) !u64 {
        return shared_fixtures.proposeBash(storage, tmp, session, "{\"description\":\"Held tool\",\"cmd\":\"true\"}");
    }

    fn sendPeer(storage: *Store, tmp: *std.testing.TmpDir, sender: []const u8, target: []const u8, text: []const u8) !u64 {
        const binding = try shared_fixtures.proposeMessageAgent(storage, tmp, sender, target, text);
        try std.testing.expect(try store_testing.sendMessage(storage, binding, target, null));
        return binding.action_id;
    }

    fn command(session: []const u8, key: []const u8, action: u64) !@import("../../command_input.zig").ActionBackgroundCommand {
        var result: @import("../../command_input.zig").ActionBackgroundCommand = .{ .action_id = action };
        try result.session.set(session);
        try result.key.set(key);
        return result;
    }

    fn promoted(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8) !u64 {
        const action = try propose(storage, tmp, session);

        var key: [64]u8 = undefined;
        var request = try command(session, try std.fmt.bufPrint(&key, "promote-{s}", .{session}), action);
        try std.testing.expect(storage.backgroundAction(.{ .command = &request }, .{}) == .accepted);
        return action;
    }

    fn finishModel(storage: *Store, tmp: *std.testing.TmpDir, binding: store_core.AttemptBinding) !void {
        try store_testing.settleItemsForTesting(storage, tmp, binding, &.{"{\"type\":\"message\",\"id\":\"answer-item\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done.\"}]}"}, "Done.");
    }

    fn expectReported(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, action: u64, visible: bool, actionable: bool) !void {
        const bytes = try testingSessionReport(storage, tmp, session, 1024 * 1024);
        defer std.testing.allocator.free(bytes);
        const decoded = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
        defer decoded.deinit();
        const report = decoded.value.object;
        const pending = report.get("actions").?.object.get("unresolved").?.array.items;
        const permissions = report.get("actionable_permissions").?.array.items;
        try std.testing.expectEqual(@as(usize, if (visible) 1 else 0), pending.len);
        try std.testing.expectEqual(@as(usize, if (actionable) 1 else 0), permissions.len);
        if (visible) try std.testing.expectEqual(action, try std.fmt.parseInt(u64, pending[0].object.get("action").?.string, 10));
        if (actionable) try std.testing.expectEqual(action, try std.fmt.parseInt(u64, permissions[0].object.get("action").?.string, 10));
        const expected: ?u64 = if (actionable) action else null;
        const first = report.get("work").?.object.get("first_action").?;
        try std.testing.expectEqual(expected, if (first == .null) null else @as(?u64, try std.fmt.parseInt(u64, first.string, 10)));
        var request: protocol.ActivityPage = .{};
        try request.session.set(session);
        const page = store_core.activityPageForTesting(storage, request) catch |err| {
            std.debug.print("native promotion Activity read: {s} visible={any} actionable={any}\n", .{ @errorName(err), visible, actionable });
            return err;
        };
        try std.testing.expectEqual(expected, page.work.work.first_action);
    }
};

test "Bash cohort leaves out a chat whose count miss survives the solo retry and tolerates a vanished call" {
    try store_testing.forEachEngine(struct {
        const Race = struct {
            storage: *Store,
            persistent: bool,
            first: u64,
            widths: [2]usize = @splat(0),
            attempts: usize = 0,

            fn afterRead(context: *anyopaque, inputs: []const action_domain.AdmitNextBash.Input) !void {
                const race: *Race = @ptrCast(@alignCast(context));
                const storage = race.storage;
                if (race.persistent and inputs[0].id == race.first) {
                    const session: []const u8 = &inputs[0].session;
                    try store_testing.exec(storage, "UPDATE session_state SET next_position=next_position+1 WHERE session_ref=?1", .{session});
                }
                if (race.attempts == race.widths.len) return;
                race.widths[race.attempts] = inputs.len;
                race.attempts += 1;
                if (!race.persistent and race.attempts == 1) {
                    try store_testing.handDelete(storage, "DELETE FROM action_operation WHERE action_id=?1", .{inputs[0].id});
                }
            }
        };

        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            for ([_]bool{ true, false }) |persistent| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const first = try shared_fixtures.configureTestSessionWithMode(&storage, "first", "bypass");
                const missed = try NativePromotion.propose(&storage, &tmp, first.slice());
                const second = try shared_fixtures.configureTestSessionWithMode(&storage, "second", "bypass");
                const survivor = try NativePromotion.propose(&storage, &tmp, second.slice());
                const capacity: action_domain.Capacity = .fromFree(2, true);
                _ = try storage.dispatchWork(false, capacity);
                var race: Race = .{ .storage = &storage, .persistent = persistent, .first = missed };
                var inputs: [2]action_domain.ActionExecutionInput = undefined;
                var admissions: Store.BashAdmissions = .{
                    .outs = &.{ &inputs[0], &inputs[1] },
                    .testing = .{ .context = &race, .afterRead = Race.afterRead },
                };
                try storage.admitBash(capacity, 30_000, .{}, &admissions);
                try std.testing.expectEqual([_]usize{ 2, 1 }, race.widths);
                try std.testing.expect(!storage.isFenced());
                if (try admissions.answered()[0] == null) {
                    try std.testing.expect(try admissions.answered()[1] == null);
                    admissions.testing = null;
                    try storage.admitBash(capacity, 30_000, .{}, &admissions);
                }
                try std.testing.expectEqual(survivor, (try admissions.answered()[0]).?.permit.binding.action_id);
                try std.testing.expect(try admissions.answered()[1] == null);
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE attempt_ordinal=1", .{}));
            }
        }
    }.run);
}

test "a damaged Bash cohort member is left out and every other member is launched and watched, before or after it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            for (0..3) |corrupt| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var actions: [3]u64 = undefined;
                var bad_digest: [32]u8 = undefined;
                for (&actions, 0..) |*action, i| {
                    var name: [32]u8 = undefined;
                    var text: [96]u8 = undefined;
                    const session = try shared_fixtures.configureTestSessionWithMode(&storage, try std.fmt.bufPrint(&name, "member-{d}", .{i}), "bypass");
                    const arguments = try std.fmt.bufPrint(&text, "{{\"description\":\"Member {d}\",\"cmd\":\"true {d}\"}}", .{ i, i });
                    action.* = try shared_fixtures.proposeBash(&storage, &tmp, session.slice(), arguments);
                    if (i == corrupt) bad_digest = protocol.contentDigest(arguments);
                }
                const capacity: action_domain.Capacity = .fromFree(actions.len, true);
                _ = try storage.dispatchWork(false, capacity);
                const digest: store_testing.Blob = .{ .bytes = &bad_digest };
                try store_testing.exec(&storage, "UPDATE content SET form=1 WHERE digest=?1", .{digest});
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE digest=?1 AND form=1", .{digest}));
                for (storage.lanes()) |*lane| lane.hand_edits.left(store_testing.engineOf(lane).totalChanges());
                var inputs: [3]action_domain.ActionExecutionInput = undefined;
                var admissions: Store.BashAdmissions = .{ .outs = &.{ &inputs[0], &inputs[1], &inputs[2] } };
                try storage.admitBash(capacity, 30_000, .{}, &admissions);
                try std.testing.expect(!storage.isFenced());
                var launched: usize = 0;
                for (admissions.answered(), &inputs) |answer, *input| {
                    const admitted = try answer orelse continue;
                    try std.testing.expect(admitted.permit.binding.action_id != actions[corrupt]);
                    try std.testing.expectEqualDeep(admitted.permit.binding, input.binding);
                    const watch = admitted.watch.?;
                    try std.testing.expect(watch.generation <= storage.recordedGeneration() and watch.staged != 0);
                    launched += 1;
                }
                try std.testing.expectEqual(@as(usize, 2), launched);
            }
        }
    }.run);
}

test "Bash cohort replays all, fewer or no candidates after a lost commit message" {
    try store_testing.forEachEngine(struct {
        const Replay = struct {
            calls: usize = 0,
            deleted: []const u64,

            storage: *Store,

            fn beforePick(context: *anyopaque) !void {
                const replay: *Replay = @ptrCast(@alignCast(context));
                const storage = replay.storage;
                replay.calls += 1;
                switch (replay.calls) {
                    1 => store_testing.engineOf(storage.testingLane()).mysql.state.testing_drop = .before_commit,
                    2 => for (replay.deleted) |id| try store_testing.handDelete(storage, "DELETE FROM action_operation WHERE action_id=?1", .{id}),
                    else => return error.ReplayedTwice,
                }
            }
        };

        fn run(case: *store_testing.Case) !void {
            if (case.engine != .mysql or case.rerun) return;
            const Drop = struct { start: usize, end: usize };
            for ([_]Drop{ .{ .start = 0, .end = 0 }, .{ .start = 0, .end = 1 }, .{ .start = 1, .end = 2 }, .{ .start = 2, .end = 3 }, .{ .start = 0, .end = 3 } }) |drop| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                var actions: [3]u64 = undefined;
                for (&actions, 0..) |*action, i| {
                    var name: [32]u8 = undefined;
                    const session = try shared_fixtures.configureTestSessionWithMode(&storage, try std.fmt.bufPrint(&name, "redo-{d}", .{i}), "bypass");
                    action.* = try NativePromotion.propose(&storage, &tmp, session.slice());
                }
                const capacity: action_domain.Capacity = .fromFree(actions.len, true);
                _ = try storage.dispatchWork(false, capacity);
                var replay: Replay = .{ .deleted = actions[drop.start..drop.end], .storage = &storage };
                var inputs: [3]action_domain.ActionExecutionInput = undefined;
                var admissions: Store.BashAdmissions = .{
                    .outs = &.{ &inputs[0], &inputs[1], &inputs[2] },
                    .testing = .{ .context = &replay, .beforePick = Replay.beforePick },
                };
                const reconnects = store_testing.engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects;
                var next: usize = 0;
                while (true) {
                    try storage.admitBash(capacity, 30_000, .{}, &admissions);
                    admissions.testing = null;
                    var any = false;
                    for (admissions.answered(), &inputs) |answer, *input| {
                        const launched = try answer orelse continue;
                        if (next == drop.start) next = drop.end;
                        try std.testing.expect(next < actions.len);
                        const id = actions[next];
                        try std.testing.expectEqual(id, launched.permit.binding.action_id);
                        try std.testing.expectEqualDeep(launched.permit.binding, input.binding);
                        try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND sender_handle=?2", .{ id, input.sender_handle.slice() }));
                        next += 1;
                        any = true;
                    }
                    if (!any) break;
                }
                if (next == drop.start) next = drop.end;
                try std.testing.expectEqual(actions.len, next);
                try std.testing.expectEqual(reconnects + 1, store_testing.engineOf(storage.testingLane()).mysql.state.testing_shape.reconnects);
                try std.testing.expectEqual(2, replay.calls);
                try std.testing.expectEqual(actions.len - replay.deleted.len, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE attempt_ordinal=1", .{}));
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "Bash cohort keeps the ready set through consecutive full groups" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const width = @import("../transition.zig").cohort_max;
            var actions: [2 * width]u64 = undefined;
            for (&actions, 0..) |*action, i| {
                var name: [32]u8 = undefined;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, try std.fmt.bufPrint(&name, "steady-{d}", .{i}), "bypass");
                action.* = try NativePromotion.propose(&storage, &tmp, session.slice());
            }
            const capacity: action_domain.Capacity = .fromFree(width, true);
            _ = try storage.dispatchWork(false, capacity);
            const ready = &storage.testingLane().ready;
            const rebuilds = ready.rebuilds;
            var inputs: [width]action_domain.ActionExecutionInput = undefined;
            var outs: [width]*action_domain.ActionExecutionInput = undefined;
            for (&outs, &inputs) |*out, *input| out.* = input;
            var admissions: Store.BashAdmissions = .{ .outs = &outs };
            for (0..2) |group| {
                try storage.admitBash(capacity, 30_000, .{}, &admissions);
                for (admissions.answered(), 0..) |answer, i| {
                    const launched = try answer orelse return error.MissingAdmission;
                    try std.testing.expectEqual(actions[group * width + i], launched.permit.binding.action_id);
                }
                try std.testing.expect(ready.trusted());
                _ = try storage.dispatchWork(false, capacity);
                try std.testing.expectEqual(rebuilds, ready.rebuilds);
            }
        }
    }.run);
}

test "Bash demand answers each ready Bash call up to the asked width, none when nothing is ready, and one while the ready set lags" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const width = @import("../transition.zig").cohort_max;
            const capacity: action_domain.Capacity = .fromFree(width, true);
            _ = try storage.dispatchWork(false, capacity);
            try std.testing.expectEqual(@as(usize, 0), storage.bashDemand(capacity, width));
            for (0..3) |i| {
                var name: [32]u8 = undefined;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, try std.fmt.bufPrint(&name, "demand-{d}", .{i}), "bypass");
                _ = try NativePromotion.propose(&storage, &tmp, session.slice());
                _ = try storage.dispatchWork(false, capacity);
                try std.testing.expectEqual(i + 1, storage.bashDemand(capacity, width));
            }
            try std.testing.expectEqual(@as(usize, 2), storage.bashDemand(capacity, 2));
            try std.testing.expectEqual(@as(usize, 0), storage.bashDemand(capacity, 0));
            storage.testingLane().ready.distrust();
            try std.testing.expectEqual(@as(usize, 1), storage.bashDemand(capacity, width));
        }
    }.run);
}

test "Bash demand counts ready Bash calls on every lane" {
    if (store_core.compiled_lanes < 2) return error.SkipZigTest;
    if (!try @import("../mysql_testing.zig").available()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try store_testing.openMysql(&storage, &tmp, std.testing.io, .{ .lanes = store_core.compiled_lanes });
    defer storage.close() catch unreachable;
    const width = @import("../transition.zig").cohort_max;
    const capacity: action_domain.Capacity = .fromFree(width, true);
    const lane_one = try bypassSessionHomedOn(&storage, 1, store_core.compiled_lanes, "demand-lane-one");
    _ = try NativePromotion.propose(&storage, &tmp, lane_one.slice());
    _ = try storage.dispatchWork(false, capacity);
    try std.testing.expectEqual(@as(usize, 1), storage.bashDemand(capacity, width));
    const lane_zero = try bypassSessionHomedOn(&storage, 0, store_core.compiled_lanes, "demand-lane-zero");
    _ = try NativePromotion.propose(&storage, &tmp, lane_zero.slice());
    _ = try storage.dispatchWork(false, capacity);
    try std.testing.expectEqual(@as(usize, 2), storage.bashDemand(capacity, width));
    try std.testing.expectEqual(@as(usize, 1), storage.bashDemand(capacity, 1));
    try std.testing.expectEqual(@as(usize, 0), storage.bashDemand(capacity, 0));
}

fn bypassSessionHomedOn(storage: *Store, home: u8, count: u8, prefix: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
    var key: [64]u8 = undefined;
    for (0..store_testing.homeDraws(count)) |index| {
        const candidate = try shared_fixtures.configureTestSessionWithMode(storage, try std.fmt.bufPrint(&key, "{s}-{d}", .{ prefix, index }), "bypass");
        const id: change_ring.Id = candidate.slice()[0..change_ring.id_bytes].*;
        if (store_slice.home(&id, count) == home) return candidate;
    }
    return error.TestUnexpectedResult;
}

test "a Bash cohort admits the calls one-at-a-time admission admits and leaves the same rows, whole or with a call deleted after the survey" {
    try store_testing.forEachEngine(struct {
        const chats = 16;
        const Leg = struct { digest: [32]u8, admitted: [chats]u64, count: usize, entries: usize };

        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |deleted| {
                const alone = try admitAtWidth(case, 1, deleted);
                const together = try admitAtWidth(case, chats, deleted);
                try std.testing.expectEqual(chats - @as(usize, @intFromBool(deleted)), alone.count);
                try std.testing.expectEqualSlices(u64, alone.admitted[0..alone.count], together.admitted[0..together.count]);
                try std.testing.expectEqualSlices(u8, &alone.digest, &together.digest);
                if (!deleted and !case.rerun) try std.testing.expectEqual(@as(usize, 1), together.entries);
            }
        }

        fn admitAtWidth(case: *store_testing.Case, width: usize, deleted: bool) !Leg {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var actions: [chats]u64 = undefined;
            for (&actions, 0..) |*action, i| {
                var name: [16]u8 = undefined;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, try std.fmt.bufPrint(&name, "cohort-{d}", .{i}), "bypass");
                action.* = try NativePromotion.propose(&storage, &tmp, session.slice());
            }
            const capacity: action_domain.Capacity = .fromFree(chats, true);
            _ = try storage.dispatchWork(false, capacity);
            if (deleted) try store_testing.handDelete(&storage, "DELETE FROM action_operation WHERE action_id=?1", .{actions[2]});
            var leg: Leg = .{ .digest = undefined, .admitted = undefined, .count = 0, .entries = 0 };
            var inputs: [chats]action_domain.ActionExecutionInput = undefined;
            var outs: [chats]*action_domain.ActionExecutionInput = undefined;
            for (&outs, &inputs) |*out, *input| out.* = input;
            while (true) {
                var admissions: Store.BashAdmissions = .{ .outs = outs[0..width] };
                const Shape = shared_fixtures.RoundMeter.QueryShape;
                const before = Shape.snapshot(&storage);
                const generation = storage.commitGeneration();
                try storage.admitBash(capacity, 30_000, .{}, &admissions);
                if (!case.rerun and !deleted and leg.entries == 0) {
                    const shape = Shape.snapshot(&storage).since(before);
                    try std.testing.expectEqual(generation + 1, storage.commitGeneration());
                    if (case.engine == .mysql) try std.testing.expectEqual(3, shape.queries) else try std.testing.expectEqual(2, shape.access_passes);
                }
                var any = false;
                for (admissions.answered(), admissions.outs) |answer, input| {
                    const admitted = (try answer) orelse continue;
                    try std.testing.expectEqualDeep(admitted.permit.binding, input.binding);
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND attempt_ordinal=1 AND sender_handle=?2", .{ input.binding.action_id, input.sender_handle.slice() }));
                    leg.admitted[leg.count] = admitted.permit.binding.action_id;
                    leg.count += 1;
                    any = true;
                }
                if (!any) break;
                leg.entries += 1;
            }
            std.mem.sort(u64, leg.admitted[0..leg.count], {}, std.sort.asc(u64));
            leg.digest = try store_testing.logicalDigest(&storage, false);
            return leg;
        }
    }.run);
}

test "native promotion keeps one attempted invocation and receipt while final input wakes the Session" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "configure", "bypass");
            const action = try NativePromotion.propose(&storage, &tmp, session.slice());
            try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
            var input: action_domain.ActionExecutionInput = undefined;
            const binding = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?.permit.binding;
            try std.testing.expectEqual(action, binding.action_id);

            var command = try NativePromotion.command(session.slice(), "promote-existing-attempt", action);
            const accepted = storage.backgroundAction(.{ .command = &command }, .{});
            try std.testing.expect(accepted == .accepted and accepted.accepted.selection.kind == .background);
            const receipt_position = accepted.accepted.selection.position;
            const receipt_content = try store_testing.queryU64(&storage, "SELECT background_content_id FROM action_operation WHERE action_id=?1", .{action});
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation a JOIN model_output_item i ON i.operation_id=a.parent_operation_id AND i.call_ordinal=a.call_ordinal " ++
                "JOIN content c ON c.content_id=i.arguments_content_id WHERE a.action_id=?1 AND a.attempt_ordinal=1 AND a.sender_handle=?2 AND a.attempt_timeout_ms=30000 AND c.byte_length=?3", .{ action, input.sender_handle.slice(), input.arguments.length }));
            const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try NativePromotion.expectCount(&storage, &tmp, session.slice(), "1");
            try NativePromotion.finishModel(&storage, &tmp, continuation);
            try NativePromotion.expectCount(&storage, &tmp, session.slice(), "1");
            const uncovered_before = try NativePromotion.uncoveredBytes(&storage, session.slice(), receipt_position - 1);
            const covered_before = try NativePromotion.uncoveredBytes(&storage, session.slice(), receipt_position);
            const receipt_bytes = try store_testing.queryU64(&storage, "SELECT byte_length FROM content WHERE content_id=?1", .{receipt_content});
            try std.testing.expectEqual(receipt_bytes, uncovered_before - covered_before);
            try std.testing.expectEqual(ActionSettlement.Outcome.effect, (try storage.settleActionAttempt(binding, .succeeded, "One invocation's final", .{})).outcome);
            try NativePromotion.expectCount(&storage, &tmp, session.slice(), "0");
            try std.testing.expectEqual(uncovered_before + "One invocation's final".len, try NativePromotion.uncoveredBytes(&storage, session.slice(), receipt_position - 1));
            try std.testing.expectEqual(covered_before + "One invocation's final".len, try NativePromotion.uncoveredBytes(&storage, session.slice(), receipt_position));

            const replay = storage.backgroundAction(.{ .command = &command }, .{});
            try std.testing.expect(replay == .accepted and replay.accepted.replayed);
            try std.testing.expectEqual(receipt_position, replay.accepted.selection.position);
            var read: @import("../../action_read.zig").Read = undefined;
            try storage.readAction(&.{ .session = session, .action_id = action }, &read);
            try std.testing.expect(read.status == .resolved);
            try std.testing.expectEqualStrings("succeeded", read.status.resolved.resolution.code.slice());
            try std.testing.expectEqualStrings("One invocation's final", read.status.resolved.window.text.slice());
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND attempt_ordinal=1 AND background_position=?2 AND background_content_id=?3 AND resolution_code='succeeded'", .{ action, receipt_position, receipt_content }));
            try std.testing.expect((try storage.admitNextModelAttempt(.{})) != null);
            try std.testing.expectEqual(@as(u64, 2), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission", .{}));
            try std.testing.expectError(error.StaleActionAttemptBinding, storage.settleActionAttempt(binding, .failed, "Replacement", .{}));
        }
    }.run);
}

test "native promotion rollback and target refusal leave the original foreground wait unchanged" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "configure", "bypass");
            const other = try configureTestSessionAsk(&storage, "other");
            const action = try NativePromotion.propose(&storage, &tmp, session.slice());

            var request = try NativePromotion.command(session.slice(), "foreign", action);
            request.session = other;
            const foreign = storage.backgroundAction(.{ .command = &request }, .{});
            try std.testing.expect(foreign == .rejected and foreign.rejected.code == .target_mismatch);
            request.session = session;
            try request.key.set("rollback");
            const contents = try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{});
            try std.testing.expect(storage.backgroundAction(.{ .command = &request }, .{ .before_commit = true }) == .infrastructure_failure);
            try std.testing.expect(storage.isFenced());
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expectEqual(contents, try store_testing.queryU64(&storage, "SELECT count(*) FROM content", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE command_key='rollback'", .{}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE background_position IS NOT NULL OR attempt_ordinal!=0 OR resolution_code IS NOT NULL", .{}));
            try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
            const accepted = storage.backgroundAction(.{ .command = &request }, .{});
            try std.testing.expect(accepted == .accepted);
            try std.testing.expectEqual(action, (try storage.nextAction(.bash, .fromFree(1, true))).?.action_id);
            try std.testing.expectEqual(action, (try storage.nextAction(.bash, .fromFree(2, true))).?.action_id);
        }
    }.run);
}

test "native promotion preserves old Turn approval discovery without launching before permission" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]enum { allow, deny, stop }{ .allow, .deny, .stop }) |choice| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSessionAsk(&storage, "configure");
                const action = try NativePromotion.promoted(&storage, &tmp, session.slice());
                const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try NativePromotion.expectReported(&storage, &tmp, session.slice(), action, true, true);
                try NativePromotion.finishModel(&storage, &tmp, continuation);
                try NativePromotion.expectReported(&storage, &tmp, session.slice(), action, true, true);
                try std.testing.expect((try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})) == null);
                if (choice == .stop) {
                    var stop = try completeSessionStop("stop-pending", session.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                } else {
                    var decision: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = action, .decision = if (choice == .allow) .allow_once else .deny };
                    try decision.key.set("decide-old-turn");
                    try std.testing.expect(storage.decidePermission(&decision, .{}) == .accepted);
                    if (choice == .allow) {
                        const selected = (try storage.nextAction(.bash, .fromFree(2, true))).?;
                        try std.testing.expectEqual(action, selected.action_id);
                        const binding = (try storage.admitActionAttempt(selected, 30_000, .{})).?.permit.binding;
                        _ = try storage.settleActionAttempt(binding, .succeeded, "Approved after Turn ended", .{});
                    }
                }
                try NativePromotion.expectReported(&storage, &tmp, session.slice(), action, false, false);
                try std.testing.expectEqual(choice != .stop, (try storage.admitNextModelAttempt(.{})) != null);
            }
        }
    }.run);
}

test "a background Action alone leaves its Session and attached parent settled, with stop offered" {
    try store_testing.forEachEngine(struct {
        fn expectWork(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, kind: []const u8, stop: bool) !void {
            _ = try shared_fixtures.expectOneWork(storage, tmp, session, kind);
            const bytes = try testingSessionReport(storage, tmp, session, 1024 * 1024);
            defer std.testing.allocator.free(bytes);
            var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
            defer report.deinit();
            try std.testing.expectEqual(stop, report.value.object.get("work").?.object.get("actions").?.object.get("stop").?.bool);
        }

        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const root = try shared_fixtures.configureTestSessionWithMode(&storage, "root", "bypass");
            var request: wire_request.ConfigureCommand = .{};
            try request.key.set("attached-child");
            request.configuration = try shared_fixtures.testingAgentSpec(&.{"bash"}, "bypass");
            request.configuration.parent.state = .value;
            try request.configuration.parent.value.set(root.slice());
            const child = (try storage.configure(&request, .{})).accepted.session;

            _ = try NativePromotion.promoted(&storage, &tmp, child.slice());
            const binding = (try storage.admitNextActionAttempt(.{ .free_credit = .multiple, .mcp_open = true }, 30_000, .{})).?.permit.binding;
            try store_testing.drainPeerMail(&storage);
            try expectWork(&storage, &tmp, child.slice(), "bash", true);
            try expectWork(&storage, &tmp, root.slice(), "working", true);
            const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try NativePromotion.finishModel(&storage, &tmp, continuation);
            try expectWork(&storage, &tmp, child.slice(), "finished", true);
            try expectWork(&storage, &tmp, root.slice(), "working", true);
            const child_turn = try store_testing.queryU64(&storage, "SELECT max(turn_id) FROM turn WHERE session_ref=?1", .{child.slice()});
            try std.testing.expect(try store_testing.deliverChildEnding(&storage, child_turn, .{}));
            while (try storage.admitNextModelAttempt(.{})) |admitted| try NativePromotion.finishModel(&storage, &tmp, admitted.permit.binding);
            try expectWork(&storage, &tmp, child.slice(), "finished", true);
            try expectWork(&storage, &tmp, root.slice(), "finished", false);

            _ = try storage.settleActionAttempt(binding, .succeeded, "Final evidence", .{});
            try store_testing.drainPeerMail(&storage);
            try expectWork(&storage, &tmp, child.slice(), "pending", true);
            try expectWork(&storage, &tmp, root.slice(), "working", true);
        }
    }.run);
}

test "native promotion Session stop reaches old background Actions through attached descendants but not standalone Sessions" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const root = try shared_fixtures.configureTestSessionWithMode(&storage, "root", "bypass");
            const standalone = try shared_fixtures.configureTestSessionWithMode(&storage, "standalone", "bypass");
            var sessions: [4]@TypeOf(root) = .{ root, undefined, undefined, standalone };
            for (1..3) |depth| {
                var request: @import("../../wire_request.zig").ConfigureCommand = .{};
                var key: [32]u8 = undefined;
                try request.key.set(try std.fmt.bufPrint(&key, "attached-{d}", .{depth}));
                request.configuration = try shared_fixtures.testingAgentSpec(&.{"bash"}, "bypass");
                request.configuration.parent.state = .value;
                try request.configuration.parent.value.set(sessions[depth - 1].slice());
                sessions[depth] = (try storage.configure(&request, .{})).accepted.session;
            }
            var bindings: [4]@import("../domain/action.zig").ActionAttemptBinding = undefined;
            for (sessions, 0..) |session, index| {
                _ = try NativePromotion.promoted(&storage, &tmp, session.slice());
                bindings[index] = (try storage.admitNextActionAttempt(.{ .free_credit = .multiple, .mcp_open = true }, 30_000, .{})).?.permit.binding;
                const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try NativePromotion.finishModel(&storage, &tmp, continuation);
            }
            try store_testing.drainPeerMail(&storage);
            var stop = try shared_fixtures.completeSessionStop("stop-root", root.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expect((try storage.actionSupersededByStop(bindings[0])) != null);
            try std.testing.expect((try storage.actionSupersededByStop(bindings[3])) == null);
            try store_testing.drainPeerMail(&storage);
            for (1..3) |depth| {
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE kind='stop' AND delivered=1 AND target_ref=?1", .{sessions[depth].slice()}));
                try std.testing.expect((try storage.actionSupersededByStop(bindings[depth])) != null);
                try std.testing.expect((try storage.actionSupersededByStop(bindings[3])) == null);
            }
            const admissions = try store_testing.queryU64(&storage, "SELECT count(*) FROM admission", .{});
            for (bindings, 0..) |binding, index| {
                _ = try storage.settleActionAttempt(binding, .succeeded, "Final evidence", .{});

                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code=?2", .{ binding.action_id, if (index == 3) @as([]const u8, "succeeded") else "cancelled" }));
            }
            try std.testing.expectEqual(admissions + 1, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission", .{}));
            const wake = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(bindings[3].action_id, try store_testing.queryU64(&storage, "SELECT m.source_action_id FROM admission m WHERE m.turn_id=?1", .{wake.turn_id}));
        }
    }.run);
}

test "native promotion Host death delivers one final Resolution without resuming or retrying the Action" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            var opened = true;
            defer if (opened) storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "configure", "bypass");
            const action = try NativePromotion.promoted(&storage, &tmp, session.slice());
            const binding = (try storage.admitNextActionAttempt(.{ .free_credit = .multiple, .mcp_open = true }, 30_000, .{})).?.permit.binding;
            const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try NativePromotion.finishModel(&storage, &tmp, continuation);
            var status: @import("../../action_read.zig").Read = undefined;
            try storage.readAction(&.{ .session = session, .action_id = action }, &status);
            try std.testing.expect(status.status == .pending);
            const receipt = try store_testing.queryU64(&storage, "SELECT background_position FROM action_operation WHERE action_id=?1", .{action});
            try storage.close();
            opened = false;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            const active = @import("../domain/action.zig").ActiveOperationFilter.empty();
            try std.testing.expect(try storage.recoverOneUncertainAction(active));
            try std.testing.expect(!try storage.recoverOneUncertainAction(active));
            try std.testing.expect((try storage.admitNextActionAttempt(.{ .free_credit = .multiple, .mcp_open = true }, 30_000, .{})) == null);
            try storage.readAction(&.{ .session = session, .action_id = action }, &status);
            try std.testing.expectEqual(receipt, try store_testing.queryU64(&storage, "SELECT background_position FROM action_operation WHERE action_id=?1", .{action}));
            try std.testing.expect(status.status == .resolved);
            try std.testing.expectEqualStrings("indeterminate", status.status.resolved.resolution.code.slice());
            try std.testing.expect(std.mem.indexOf(u8, status.status.resolved.window.text.slice(), "not replayed") != null);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND attempt_ordinal=1 AND background_position=?2", .{ action, receipt }));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission m JOIN action_operation a ON a.action_id=m.source_action_id WHERE a.action_id=?1 AND m.content_id=a.resolution_content_id", .{action}));
            try storage.close();
            opened = false;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            opened = true;
            try std.testing.expect(!try storage.recoverOneUncertainAction(active));
            const wake = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try NativePromotion.finishModel(&storage, &tmp, wake);
            try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
            try std.testing.expectError(error.StaleActionAttemptBinding, storage.settleActionAttempt(binding, .succeeded, "Cannot replace recovery evidence", .{}));
        }
    }.run);
}

test "native promotion reports stopped Actions until settlement while suppressing approval and dispatch" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |terminal| {
                for ([_]bool{ false, true }) |owed| {
                    for ([_]bool{ false, true }) |attempted| {
                        var tmp = std.testing.tmpDir(.{});
                        defer tmp.cleanup();
                        var storage: Store = undefined;
                        try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                        defer storage.close() catch unreachable;
                        const root = try configureTestSessionAsk(&storage, "root");
                        const session = if (owed) child: {
                            var child: wire_request.ConfigureCommand = .{};
                            try child.key.set("child");
                            child.configuration = try shared_fixtures.testingAgentSpec(&.{"bash"}, "ask");
                            child.configuration.parent.state = .value;
                            try child.configuration.parent.value.set(root.slice());
                            break :child (try storage.configure(&child, .{})).accepted.session;
                        } else root;
                        const action = try NativePromotion.promoted(&storage, &tmp, session.slice());
                        if (owed) try store_testing.drainPeerMail(&storage);
                        const binding: ?action_domain.ActionAttemptBinding = if (attempted) held: {
                            var allow: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = action, .decision = .allow_once };
                            try allow.key.set("allow-held");
                            try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
                            break :held (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
                        } else null;
                        const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                        if (terminal) try NativePromotion.finishModel(&storage, &tmp, continuation);
                        try NativePromotion.expectReported(&storage, &tmp, session.slice(), action, true, !attempted);
                        var stop = try completeSessionStop("stop-selected", root.slice());
                        try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                        try NativePromotion.expectReported(&storage, &tmp, session.slice(), action, owed or attempted, owed and !attempted);
                        try std.testing.expect((try storage.nextAction(.bash, .fromFree(2, true))) == null);
                        if (owed) {
                            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE kind='stop' AND delivered IS NULL AND target_ref=?1", .{session.slice()}));
                            try store_testing.drainPeerMail(&storage);
                        }
                        try NativePromotion.expectReported(&storage, &tmp, session.slice(), action, attempted, false);
                        if (terminal and attempted) {
                            const bytes = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
                            defer std.testing.allocator.free(bytes);
                            const report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                            defer report.deinit();
                            try std.testing.expectEqualStrings("1", report.value.object.get("actions").?.object.get("count").?.string);
                        }
                        if (binding) |held| {
                            try std.testing.expect((try storage.actionSupersededByStop(held)) != null);
                            _ = try storage.settleActionAttempt(held, .succeeded, "Terminal evidence after stop", .{});
                        }
                        try NativePromotion.expectReported(&storage, &tmp, session.slice(), action, false, false);
                        if (terminal) {
                            const bytes = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
                            defer std.testing.allocator.free(bytes);
                            const report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
                            defer report.deinit();
                            try std.testing.expectEqualStrings("0", report.value.object.get("actions").?.object.get("count").?.string);
                        }
                    }
                }
            }
        }
    }.run);
}

test "background final input joins the next Turn boundary without changing an in-flight request and wakes idle Sessions once" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]enum { running, answered, reopened_idle }{ .running, .answered, .reopened_idle }) |timing| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "configure", "bypass");
                const action = try NativePromotion.promoted(&storage, &tmp, session.slice());
                const effect = (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
                const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const cutoff = try store_testing.queryU64(&storage, "SELECT input_cutoff FROM model_call WHERE operation_id=?1", .{current.operation_id});
                if (timing != .running) try NativePromotion.finishModel(&storage, &tmp, current);
                if (timing == .reopened_idle) {
                    try storage.close();
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                }
                const text = "Final result \u{96ea}\nwith original bytes";
                _ = try storage.settleActionAttempt(effect, .succeeded, text, .{});
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission m JOIN action_operation a ON a.action_id=m.source_action_id JOIN admission d ON d.admission_id=m.admission_id WHERE a.action_id=?1 AND m.content_id=a.resolution_content_id AND d.turn_id IS NULL", .{action}));
                try std.testing.expectEqual(cutoff, try store_testing.queryU64(&storage, "SELECT input_cutoff FROM model_call WHERE operation_id=?1", .{current.operation_id}));
                if (timing == .running) {
                    try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
                    const arguments = "{\"description\":\"Continue the running Turn\",\"cmd\":\"true\"}";
                    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments, .{});
                    defer std.testing.allocator.free(encoded);
                    try settleCallsForTesting(&storage, &tmp, current, "next-calls", &.{.{
                        .item_id = "next-call-item",
                        .name = "bash",
                        .encoded_call_id = "next-call-id",
                        .decoded_call_id = "next-call-id",
                        .encoded_arguments = encoded[1 .. encoded.len - 1],
                        .decoded_arguments = arguments,
                    }});
                    const sibling = (try storage.admitNextActionAttempt(.fromFree(1, true), 30_000, .{})).?.permit.binding;
                    _ = try storage.settleActionAttempt(sibling, .succeeded, "Continued", .{});
                }

                var replay = try NativePromotion.command(session.slice(), "fresh-control-after-final", action);
                try std.testing.expect(storage.backgroundAction(.{ .command = &replay }, .{}) == .accepted);
                try storage.close();
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                if (timing == .running) {
                    try std.testing.expectEqual(current.turn_id, next.turn_id);
                } else try std.testing.expect(current.turn_id != next.turn_id);
                try std.testing.expectEqual(next.turn_id, try store_testing.queryU64(&storage, "SELECT m.turn_id FROM admission m WHERE m.source_action_id=?1", .{action}));
                var page: store_testing.TestingPage = undefined;
                page.open(&storage, next);
                defer page.close();
                var position: u64 = 0;
                var finals: usize = 0;
                while (try page.nextEntry(position)) |entry| {
                    position = entry.position;
                    if (entry.kind == .tool_results) {
                        while (try page.nextToolResult()) |_| {}
                    }
                    if (entry.source_action) |source| {
                        try std.testing.expectEqual(action, source.id);
                        try std.testing.expectEqualStrings(session.slice(), &source.session);
                        var reader: store_testing.TestingReader = undefined;
                        try page.openContent(entry.content.?, &reader);
                        defer reader.close();
                        var bytes: [128]u8 = undefined;
                        const count = try reader.read(0, &bytes);
                        try std.testing.expectEqualStrings(text, bytes[0..count]);
                        finals += 1;
                    }
                }
                try std.testing.expectEqual(@as(usize, 1), finals);
                const activity = try store_core.activityPageForTesting(&storage, .{ .session = session });
                var received: usize = 0;
                for (activity.items[0..activity.count]) |item| switch (item.value) {
                    .received, .user => |message| if (message.origin == .action) {
                        try std.testing.expectEqual(action, message.origin.action);
                        try std.testing.expectEqual(@as(u64, text.len), message.content.value.text.length);
                        try std.testing.expectEqualSlices(u8, &protocol.contentDigest(text), &message.content.value.text.digest);
                        if (item.value == .received) received += 1;
                    },
                    else => {},
                };
                try std.testing.expectEqual(@as(usize, 1), received);
                const person = try store_core.activityPageForTesting(&storage, .{ .session = session, .kinds = .initOne(.admission) });
                for (person.items[0..person.count]) |item| try std.testing.expect(item.value.admission.origin == .person);
                try NativePromotion.finishModel(&storage, &tmp, next);
                try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE source_action_id=?1", .{action}));
            }
        }
    }.run);
}

test "background final input covers every live Action Resolution without a second payload" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(action_domain.ActionResolutionCode)) |code| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "configure", "bypass");
                const action = try NativePromotion.promoted(&storage, &tmp, session.slice());
                const effect = (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
                const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try NativePromotion.finishModel(&storage, &tmp, current);
                _ = try storage.settleActionAttempt(effect, code, @tagName(code), .{});
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission m JOIN action_operation a ON a.action_id=m.source_action_id WHERE a.action_id=?1 AND m.content_id=a.resolution_content_id AND a.resolution_code=?2", .{ action, @tagName(code) }));
                try std.testing.expect((try storage.admitNextModelAttempt(.{})) != null);
            }
        }
    }.run);
}

test "background final input and Resolution roll back together then recover once across Host restarts" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "configure", "bypass");
            const action = try NativePromotion.promoted(&storage, &tmp, session.slice());
            const effect = (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
            const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try NativePromotion.finishModel(&storage, &tmp, current);
            try std.testing.expectError(error.InjectedCommitFailure, storage.settleActionAttempt(effect, .storage_failed, "Rolled back", .{ .before_commit = true }));
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE source_action_id=?1", .{action}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NOT NULL", .{action}));
            try expectActionEvidence(&storage, session.slice(), action, .attempted, null);
            try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
            for (0..2) |_| {
                try storage.close();
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                try expectActionEvidence(&storage, session.slice(), action, .attempted, .{ .primary = .{ .cause = .interrupted, .effect = .possible } });
                try std.testing.expect(!try storage.recoverOneUncertainAction(.empty()));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE source_action_id=?1", .{action}));
            }
            try std.testing.expect((try storage.admitNextModelAttempt(.{})) != null);
        }
    }.run);
}

test "background final input from stopped and archived sources never restarts their Session" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |archive| {
                for ([_]bool{ false, true }) |recover| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const session = try shared_fixtures.configureTestSessionWithMode(&storage, "configure", "bypass");
                    const action = try NativePromotion.promoted(&storage, &tmp, session.slice());
                    const effect = (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
                    const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    try NativePromotion.finishModel(&storage, &tmp, current);
                    if (archive) {
                        var command: protocol.SessionArchiveCommand = .{ .session = session, .archived = true };
                        try command.key.set("archive-source");
                        try std.testing.expect(storage.archiveSession(&command, .{}) == .accepted);
                    } else {
                        var command = try completeSessionStop("stop-source", session.slice());
                        try std.testing.expect(storage.stopSession(&command, .{}) == .accepted);
                    }
                    if (recover) {
                        try storage.close();
                        try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                        try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
                    } else {
                        _ = try storage.settleActionAttempt(effect, .cancelled, "Stopped", .{});
                        try std.testing.expectError(error.StaleActionAttemptBinding, storage.settleActionAttempt(effect, .cancelled, "Stopped twice", .{}));
                    }
                    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE source_action_id=?1", .{action}));
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NOT NULL", .{action}));
                    try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
                }
            }
        }
    }.run);
}

test "background final input admitted before Session stop remains admitted without a fabricated Turn" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "configure", "bypass");
            const action = try NativePromotion.promoted(&storage, &tmp, session.slice());
            const effect = (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
            const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try NativePromotion.finishModel(&storage, &tmp, current);
            _ = try storage.settleActionAttempt(effect, .succeeded, "Before stop", .{});
            const position = try store_testing.queryU64(&storage, "SELECT admission_position FROM admission WHERE source_action_id=?1", .{action});
            var stop = try completeSessionStop("stop-after-admission", session.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission m WHERE m.source_action_id=?1 AND m.admission_position=?2 AND m.turn_id IS NULL", .{ action, position }));
            try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
            try storage.close();
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            try std.testing.expectEqual(position, try store_testing.queryU64(&storage, "SELECT admission_position FROM admission WHERE source_action_id=?1", .{action}));
            try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
        }
    }.run);
}

test "native promotion replays an old capacity refusal while fresh selection has no capacity policy" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "configure", "bypass");
            var old = try NativePromotion.command(session.slice(), "old-capacity-refusal", 0);
            try std.testing.expect(storage.backgroundAction(.{ .command = &old }, .{}) == .rejected);
            try store_testing.exec(&storage, "UPDATE command SET code='background_unavailable' WHERE command_key=?1", .{old.key.slice()});
            const replay = storage.backgroundAction(.{ .command = &old }, .{});
            try std.testing.expect(replay == .rejected and replay.rejected.replayed);
            try std.testing.expectEqual(@import("../../action_control.zig").Rejection.background_unavailable, replay.rejected.code);
            const action = try NativePromotion.propose(&storage, &tmp, session.slice());
            var fresh = try NativePromotion.command(session.slice(), "fresh-promotion", action);
            try std.testing.expect(storage.backgroundAction(.{ .command = &fresh }, .{}) == .accepted);
        }
    }.run);
}

test "automatic background promotion shares receipts replay stop and the original timeout" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]enum { success, stopped, final }{ .success, .stopped, .final }) |state| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "configure", "bypass");
                const action = try NativePromotion.propose(&storage, &tmp, session.slice());
                const binding = (try storage.admitNextActionAttempt(.fromFree(2, true), 1234, .{})).?.permit.binding;
                const deadline = try store_testing.queryU64(&storage, "SELECT attempt_timeout_ms FROM action_operation WHERE action_id=?1", .{action});
                if (state == .stopped) {
                    var stop = try completeSessionStop("stop", session.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                }
                if (state == .final) _ = try storage.settleActionAttempt(binding, .succeeded, "done", .{});
                const reply = storage.backgroundAction(.{ .live_action = .{ .session = binding.session, .action_id = action } }, .{});
                if (state == .stopped) {
                    try std.testing.expectEqual(@import("../../action_control.zig").Rejection.source_stopped, reply.rejected.code);
                    try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND background_position IS NOT NULL", .{action}));
                } else {
                    try std.testing.expectEqual(if (state == .final) .final else @as(@FieldType(@import("../../action_control.zig").Selection, "kind"), .background), reply.accepted.selection.kind);
                    const replay = storage.backgroundAction(.{ .live_action = .{ .session = binding.session, .action_id = action } }, .{});
                    try std.testing.expect(replay.accepted.replayed);
                    try std.testing.expectEqual(reply.accepted.selection, replay.accepted.selection);
                    try std.testing.expectEqual(deadline, try store_testing.queryU64(&storage, "SELECT attempt_timeout_ms FROM action_operation WHERE action_id=?1", .{action}));
                    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT attempt_ordinal FROM action_operation WHERE action_id=?1", .{action}));
                    try std.testing.expect((try storage.admitNextModelAttempt(.{})) != null);
                }
            }
        }
    }.run);
}

test "forwarded denial and supersession keep evidence on the Action Session" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try store_testing.configureTestSession(&storage, "approval-parent");
            const child = try configureTestSessionAsk(&storage, "approval-child");
            try store_testing.attach(&storage, parent.slice(), child.slice());
            try submitTestMessage(&storage, &tmp, "approval-input", "approval-input", child.slice(), "run");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, binding, "approval-calls");
            try store_testing.drainPeerMail(&storage);

            const first = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation WHERE session_ref=?1", .{child.slice()});
            var deny: protocol.PermissionDecisionCommand = .{ .session = parent, .action_id = first };
            try deny.key.set("parent-denial");
            try std.testing.expect(storage.decidePermission(&deny, .{}) == .accepted);
            try std.testing.expect(storage.decidePermission(&deny, .{}).accepted.replayed);

            try submitTestMessage(&storage, &tmp, "approval-next", "approval-next", child.slice(), "new instructions");
            const pending = (try storage.nextCoreWork(.fromFree(2, true))).?.auto_deny;
            try std.testing.expectEqualStrings(child.slice(), pending.session.slice());
            try std.testing.expect(pending.action_id != first);
            var supersede: protocol.PermissionDecisionCommand = .{ .session = pending.session, .action_id = pending.action_id };
            try supersede.key.set("message-supersession");
            try std.testing.expect(storage.declineForMessage(&supersede, .{}) == .accepted);
            try std.testing.expect(storage.declineForMessage(&supersede, .{}).accepted.replayed);

            try expectActionEvidence(&storage, child.slice(), first, .unattempted, .{ .primary = .{ .cause = .{ .tool = .denied }, .effect = .excluded } });
            try expectActionEvidence(&storage, child.slice(), pending.action_id, .unattempted, .{ .primary = .{ .cause = .{ .tool = .superseded }, .effect = .excluded } });
            const api = @import("../../diagnostic_read.zig");
            var request: api.Request = .{};
            try request.session.set(parent.slice());
            var page: api.Page = undefined;
            try storage.readDiagnostics(&request, &page);
            try std.testing.expectEqual(0, page.count);
        }
    }.run);
}

test "a forwarded denial before Stop admits final input once on the Action Session" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const parent = try store_testing.configureTestSession(&storage, "denial-parent");
            const child = try configureTestSessionAsk(&storage, "denial-child");
            try store_testing.attach(&storage, parent.slice(), child.slice());
            const action = try NativePromotion.promoted(&storage, &tmp, child.slice());
            try store_testing.drainPeerMail(&storage);
            var deny: protocol.PermissionDecisionCommand = .{ .session = parent, .action_id = action };
            try deny.key.set("deny-before-stop");
            try std.testing.expect(storage.decidePermission(&deny, .{}) == .accepted);
            const stop = try completeSessionStop("stop-after-denial", child.slice());
            try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            try std.testing.expect(storage.decidePermission(&deny, .{}).accepted.replayed);
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE source_action_id=?1 AND session_ref=?2", .{ action, child.slice() }));
            try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1", .{parent.slice()}));
        }
    }.run);
}

test "background stop receipt suppresses final admission across settlement recovery and permission decisions" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]enum { settle, recover, deny }{ .settle, .recover, .deny }) |ending| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const parent = try shared_fixtures.configureTestSessionWithMode(&storage, "parent", "bypass");
                var configure: wire_request.ConfigureCommand = .{};
                try configure.key.set("attached-child");
                configure.configuration = try shared_fixtures.testingAgentSpec(&.{"bash"}, if (ending == .deny) "ask" else "bypass");
                configure.configuration.parent.state = .value;
                try configure.configuration.parent.value.set(parent.slice());
                const child = (try storage.configure(&configure, .{})).accepted.session;
                const action = try NativePromotion.promoted(&storage, &tmp, child.slice());
                if (ending == .deny) try store_testing.drainPeerMail(&storage);
                const binding = if (ending != .deny) (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding else null;
                var stop = try completeSessionStop("stop-parent", parent.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM session_mail WHERE target_ref=?1 AND kind='stop' AND delivered IS NULL", .{child.slice()}));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM command WHERE session_ref=?1", .{child.slice()}));
                try store_testing.drainPeerMail(&storage);
                switch (ending) {
                    .settle => {
                        try std.testing.expectEqual(ActionSettlement.Outcome.session_stop, (try storage.settleActionAttempt(binding.?, .succeeded, "Final after parent stop", .{})).outcome);
                        try std.testing.expectError(error.StaleActionAttemptBinding, storage.settleActionAttempt(binding.?, .succeeded, "Duplicate", .{}));
                    },
                    .recover => {
                        try storage.close();
                        try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                        try std.testing.expect(try storage.recoverOneUncertainAction(ActiveOperationFilter.empty()));
                        try std.testing.expect(!try storage.recoverOneUncertainAction(ActiveOperationFilter.empty()));
                    },
                    .deny => {
                        for ([_]@TypeOf(child){ child, parent }, 0..) |target, i| {
                            var decision: protocol.PermissionDecisionCommand = .{ .action_id = action, .decision = .deny, .session = target };
                            try decision.key.set(if (i == 0) "deny-after-parent-stop" else "forwarded-deny-after-stop");
                            try std.testing.expectEqual(.action_not_pending, storage.decidePermission(&decision, .{}).rejected.code);
                            try std.testing.expect(storage.decidePermission(&decision, .{}).rejected.replayed);
                        }
                    },
                }
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NOT NULL", .{action}));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE source_action_id=?1", .{action}));
                const operations = try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{});
                try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
                try std.testing.expectEqual(operations, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
            }
        }
    }.run);
}

test "queue records source kinds and source predicates for person peer and action final" {
    const sourced_input = @import("../domain/sourced_input.zig");
    const rules = @import("../rules/rule.zig");
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]enum { person, peer, action_final }{ .person, .peer, .action_final }) |source| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const parent = try shared_fixtures.configurePeerSender(&storage, "source-parent");
                var configure: wire_request.ConfigureCommand = .{};
                try configure.key.set("source-child");
                configure.configuration = try shared_fixtures.testingAgentSpec(&.{"bash"}, "bypass");
                configure.configuration.parent.state = .value;
                try configure.configuration.parent.value.set(parent.slice());
                const child = (try storage.configure(&configure, .{})).accepted.session;
                const action = try NativePromotion.promoted(&storage, &tmp, child.slice());
                const binding = (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
                var key_buffer: [64]u8 = undefined;
                const key: []const u8 = switch (source) {
                    .person => blk: {
                        try submitTestMessage(&storage, &tmp, "source-person", "source-person-key", child.slice(), "Person input");
                        break :blk "source-person-key";
                    },
                    .peer => blk: {
                        const sender_action = try NativePromotion.sendPeer(&storage, &tmp, parent.slice(), child.slice(), "Peer input");
                        break :blk try std.fmt.bufPrint(&key_buffer, "rui.core/message_agent/{d}", .{sender_action});
                    },
                    .action_final => blk: {
                        _ = try storage.settleActionAttempt(binding, .succeeded, "Final input", .{});
                        break :blk "";
                    },
                };
                const where = " FROM admission m WHERE m.session_ref=?1 AND (m.command_key=?2 OR m.source_action_id=?3)";
                const args = .{ child.slice(), key, action };
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*)" ++ where, args));
                const kind: u64 = switch (source) {
                    .person => 1,
                    .peer => 2,
                    .action_final => 3,
                };
                try std.testing.expectEqual(kind, try store_testing.queryU64(&storage, "SELECT m.source_kind" ++ where, args));
                try std.testing.expectEqual(@as(u64, if (source == .person) 1 else 0), try store_testing.queryU64(&storage, "SELECT count(*)" ++ where ++ " AND " ++ rules.render(sourced_input.person("m")), args));
                try std.testing.expectEqual(@as(u64, if (source != .action_final) 1 else 0), try store_testing.queryU64(&storage, "SELECT count(*)" ++ where ++ " AND " ++ rules.render(sourced_input.message("m")), args));
                const constraint_error = if (case.engine == .mysql) error.MysqlFixtureFailed else error.StatementFailed;
                const contradictory_kind: u64 = if (source == .person) 2 else 1;
                try std.testing.expectError(constraint_error, store_testing.exec(&storage, "UPDATE admission SET source_kind=?4 WHERE session_ref=?1 AND (command_key=?2 OR source_action_id=?3)", .{ child.slice(), key, action, contradictory_kind }));
                try std.testing.expectEqual(kind, try store_testing.queryU64(&storage, "SELECT m.source_kind" ++ where, args));
            }
        }
    }.run);
}

test "background stop receipt excludes person peer and previously admitted final input at active and idle boundaries" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]enum { person, peer, action_final }{ .person, .peer, .action_final }) |source| {
                for ([_]bool{ false, true }) |idle| {
                    var tmp = std.testing.tmpDir(.{});
                    defer tmp.cleanup();
                    var storage: Store = undefined;
                    try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                    defer storage.close() catch unreachable;
                    const parent = try shared_fixtures.configurePeerSender(&storage, "parent");
                    var configure: wire_request.ConfigureCommand = .{};
                    try configure.key.set("attached-child");
                    configure.configuration = try shared_fixtures.testingAgentSpec(&.{"bash"}, "bypass");
                    configure.configuration.parent.state = .value;
                    try configure.configuration.parent.value.set(parent.slice());
                    const child = (try storage.configure(&configure, .{})).accepted.session;
                    const peer_send = if (source == .peer) try shared_fixtures.proposeMessageAgent(&storage, &tmp, parent.slice(), child.slice(), "Pending peer input") else null;
                    const promoted = try NativePromotion.promoted(&storage, &tmp, child.slice());
                    const binding = (try storage.admitActionAttempt(.{ .session = child.slice()[0..@import("../../session_id.zig").bytes].*, .action_id = promoted, .runner = .bash, .background = true }, 30_000, .{})).?.permit.binding;
                    if (idle) {
                        const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                        try NativePromotion.finishModel(&storage, &tmp, continuation);
                    }
                    switch (source) {
                        .person => try submitTestMessage(&storage, &tmp, "late-person", "late-person-key", child.slice(), "Pending person input"),
                        .peer => {
                            try std.testing.expect(try store_testing.sendMessage(&storage, peer_send.?, child.slice(), null));
                            const continuation = (try storage.admitModelAttempt(if (idle) .open_turn_message else .tool_continuation, .{})).?.permit.binding;
                            try NativePromotion.finishModel(&storage, &tmp, continuation);
                        },
                        .action_final => _ = (try storage.settleActionAttempt(binding, .succeeded, "Final before stop", .{})).outcome,
                    }
                    const admissions = try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{child.slice()});
                    try std.testing.expect(admissions > 0);
                    try store_testing.drainPeerMail(&storage);
                    var stop = try completeSessionStop("stop-parent", parent.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                    try store_testing.drainPeerMail(&storage);
                    const operations = try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{});
                    try std.testing.expect((try storage.admitModelAttempt(.message, .{})) == null);
                    try std.testing.expect((try storage.admitModelAttempt(.open_turn_message, .{})) == null);
                    try std.testing.expect((try storage.admitModelAttempt(.tool_continuation, .{})) == null);
                    try std.testing.expectEqual(admissions, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{child.slice()}));
                    try std.testing.expectEqual(operations, try store_testing.queryU64(&storage, "SELECT count(*) FROM model_call", .{}));
                    if (source != .action_final) _ = try storage.settleActionAttempt(binding, .succeeded, "Final after settled stop", .{});
                    try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
                    try std.testing.expectEqual(admissions, try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE session_ref=?1 AND turn_id IS NULL", .{child.slice()}));
                }
            }
        }
    }.run);
}

test "native promotion after stop receipt refuses a foreground call and preserves an earlier receipt" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |promoted| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const parent = try shared_fixtures.configureTestSessionWithMode(&storage, "parent", "bypass");
                var configure: wire_request.ConfigureCommand = .{};
                try configure.key.set("attached-child");
                configure.configuration = try shared_fixtures.testingAgentSpec(&.{"bash"}, "bypass");
                configure.configuration.parent.state = .value;
                try configure.configuration.parent.value.set(parent.slice());
                const child = (try storage.configure(&configure, .{})).accepted.session;
                const action = try NativePromotion.propose(&storage, &tmp, child.slice());
                const binding = (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
                var before = try NativePromotion.command(child.slice(), "promote-before-stop", action);
                if (promoted) try std.testing.expect(storage.backgroundAction(.{ .command = &before }, .{}) == .accepted);
                var stop = try completeSessionStop("stop-parent", parent.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                try store_testing.drainPeerMail(&storage);
                var after = try NativePromotion.command(child.slice(), "promote-after-stop", action);
                const reply = storage.backgroundAction(.{ .command = &after }, .{});
                if (promoted) {
                    try std.testing.expect(reply == .accepted);
                    try std.testing.expectEqual(@import("../../action_control.zig").Selection{ .kind = .background, .position = try store_testing.queryU64(&storage, "SELECT background_position FROM action_operation WHERE action_id=?1", .{action}) }, reply.accepted.selection);
                } else {
                    try std.testing.expect(reply == .rejected);
                    try std.testing.expectEqual(@import("../../action_control.zig").Rejection.source_stopped, reply.rejected.code);
                }
                try std.testing.expectEqual(ActionSettlement.Outcome.session_stop, (try storage.settleActionAttempt(binding, .succeeded, "Stopped", .{})).outcome);
                try std.testing.expect((try storage.admitNextModelAttempt(.{})) == null);
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE source_action_id=?1", .{action}));
            }
        }
    }.run);
}

test "interrupt regression: a new Message declines pending approvals through the permission owner" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try configureTestSessionAsk(&storage, "message-decline-config");
            const parent = try store_testing.configureTestSession(&storage, "message-decline-parent");
            try store_testing.attach(&storage, parent.slice(), session.slice());
            try submitTestMessage(&storage, &tmp, "message-decline-first", "message-decline-first", session.slice(), "run");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, binding, "message-decline-calls");
            try store_testing.drainPeerMail(&storage);
            try std.testing.expect((try storage.nextCoreWork(.fromFree(2, true))) == null);
            try submitTestMessage(&storage, &tmp, "message-decline-next", "message-decline-next", session.slice(), "new instructions");
            for ([_]@TypeOf(session){ session, parent }) |target| {
                const work = (try storage.nextCoreWork(.fromFree(2, true))).?;
                try std.testing.expect(work == .auto_deny);
                var late_allow: protocol.PermissionDecisionCommand = .{ .action_id = work.auto_deny.action_id, .decision = .allow_once };
                late_allow.session = target;
                const allow_key = try std.fmt.bufPrint(&late_allow.key.bytes, "late-allow-{d}", .{late_allow.action_id});
                late_allow.key.len = allow_key.len;
                const late_result = storage.decidePermission(&late_allow, .{});
                try std.testing.expect(late_result == .rejected and late_result.rejected.code == .action_not_pending);
                var decision: protocol.PermissionDecisionCommand = .{ .action_id = work.auto_deny.action_id };
                decision.session = work.auto_deny.session;
                const key = try std.fmt.bufPrint(&decision.key.bytes, "rui.core/message-decline/{d}", .{decision.action_id});
                decision.key.len = key.len;
                try std.testing.expectEqualStrings(session.slice(), decision.session.slice());
                try std.testing.expect(storage.declineForMessage(&decision, .{}) == .accepted);
                try std.testing.expect(storage.declineForMessage(&decision, .{}).accepted.replayed);
                try expectActionEvidence(&storage, session.slice(), decision.action_id, .unattempted, .{ .primary = .{ .cause = .{ .tool = .superseded }, .effect = .excluded } });
                const content_id = try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1 AND resolution_code='denied'", .{decision.action_id});
                try expectContent(&storage, try testingContentReference(&storage, content_id), "declined: a new message arrived; ask again if still needed");
            }
            try std.testing.expect((try storage.nextCoreWork(.fromFree(2, true))) == null);
            const continued = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try std.testing.expectEqual(binding.turn_id, continued.turn_id);
            var page: store_testing.TestingPage = undefined;
            page.open(&storage, continued);
            defer page.close();
            var position: u64 = 0;
            var seen: usize = 0;
            while (try page.nextEntry(position)) |entry| {
                position = entry.position;
                if (entry.kind != .tool_results) continue;
                while (try page.nextToolResult()) |result| {
                    var reader: store_testing.TestingReader = undefined;
                    try page.openContent(result.output.?, &reader);
                    defer reader.close();
                    var bytes: [256]u8 = undefined;
                    const length = try reader.read(0, &bytes);
                    try std.testing.expectEqualStrings("declined: a new message arrived; ask again if still needed", bytes[0..length]);
                    seen += 1;
                }
            }
            try std.testing.expectEqual(@as(usize, 2), seen);
        }
    }.run);
}

test "interrupt regression: Message declines background approval through originating Turn lifecycle" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]enum { current, continued, completed, selected }{ .current, .continued, .completed, .selected }) |stage| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try configureTestSessionAsk(&storage, "background-approval");
                const action = try NativePromotion.promoted(&storage, &tmp, session.slice());
                if (stage != .current) {
                    const continuation = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                    if (stage == .completed or stage == .selected) try NativePromotion.finishModel(&storage, &tmp, continuation);
                }
                try submitTestMessage(&storage, &tmp, "background-new", "background-new", session.slice(), "new instructions");
                if (stage == .selected) _ = try storage.admitNextModelAttempt(.{});
                var allow: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = action, .decision = .allow_once };
                try allow.key.set("late-background-allow");
                const result = storage.decidePermission(&allow, .{});
                try std.testing.expect(result == .rejected and result.rejected.code == .action_not_pending);
                const work = (try storage.nextCoreWork(.fromFree(2, true))).?;
                try std.testing.expect(work == .auto_deny);
                try std.testing.expectEqual(action, work.auto_deny.action_id);
                var decision: protocol.PermissionDecisionCommand = .{ .session = session, .action_id = action };
                try decision.key.set("background-message-denial");
                try std.testing.expect(storage.declineForMessage(&decision, .{}) == .accepted);
                const content = try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1 AND resolution_code='denied'", .{action});
                try expectContent(&storage, try testingContentReference(&storage, content), "declined: a new message arrived; ask again if still needed");
            }
        }
    }.run);
}

test "interrupt regression: person and peer Messages decline approval alongside running Action promotion" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |peer| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const sender = try shared_fixtures.configurePeerSender(&storage, "sender");
                const target = try configureTestSessionAsk(&storage, "target");
                const sender_action = try shared_fixtures.proposeMessageAgent(&storage, &tmp, sender.slice(), target.slice(), "new peer message");
                try submitTestMessage(&storage, &tmp, "seed", "seed", target.slice(), "run both");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleTwoActionsForTesting(&storage, &tmp, model, "mixed-calls");
                const running_id = try store_testing.queryU64(&storage, "SELECT min(action_id) FROM action_operation WHERE parent_operation_id=?1", .{model.operation_id});
                var allow: protocol.PermissionDecisionCommand = .{ .action_id = running_id, .decision = .allow_once };
                try allow.key.set("allow-running");
                allow.session = target;
                try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
                const running = (try storage.admitActionAttempt(.{ .session = model.session, .action_id = running_id, .runner = .bash }, 30_000, .{})).?.permit.binding;
                try std.testing.expectEqual(running_id, running.action_id);
                var watch: MessageCutoff = undefined;
                try storage.withActionLaunchHandoff(running, null, null, &watch, struct {
                    fn capture(out: *MessageCutoff, value: MessageCutoff) !void {
                        out.* = value;
                    }
                }.capture);
                const cutoff = watch.cutoff;
                try std.testing.expectEqualStrings(target.slice(), &watch.session);
                try std.testing.expect(!try storage.messageAfterActionLaunch(running, cutoff));
                try std.testing.expect(!storage.sessionMessaged(&watch.session, watch.generation, storage.recordedGeneration(), watch.staged));
                try submitTestMessage(&storage, &tmp, "other-message", "other-message", sender.slice(), "elsewhere");
                try std.testing.expect(!storage.sessionMessaged(&watch.session, watch.generation, storage.recordedGeneration(), watch.staged));
                const before_message = storage.recordedGeneration();
                if (peer) {
                    try std.testing.expect(try store_testing.sendMessage(&storage, sender_action, target.slice(), null));
                } else {
                    try submitTestMessage(&storage, &tmp, "person-message", "person-message", target.slice(), "new person message");
                }
                try std.testing.expect(storage.sessionMessaged(&watch.session, before_message, storage.recordedGeneration(), watch.staged));
                try std.testing.expect(try storage.messageAfterActionLaunch(running, cutoff));
                try std.testing.expect(storage.backgroundAction(.{ .live_action = .{ .session = running.session, .action_id = running.action_id } }, .{}) == .accepted);
                const work = (try storage.nextCoreWork(.fromFree(2, true))).?;
                try std.testing.expect(work == .auto_deny);
                var decision: protocol.PermissionDecisionCommand = .{ .action_id = work.auto_deny.action_id };
                decision.session = work.auto_deny.session;
                try decision.key.set("message-denial");
                try std.testing.expect(storage.declineForMessage(&decision, .{}) == .accepted);
                const content = try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1 AND resolution_code='denied'", .{decision.action_id});
                try expectContent(&storage, try testingContentReference(&storage, content), "declined: a new message arrived; ask again if still needed");
                try std.testing.expect(!try storage.messageAfterActionLaunch(running, cutoff));
            }
        }
    }.run);
}

test "interrupt regression: Message promotion watches running calls and ignores earlier and background-final inputs" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for (0..3) |scenario| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "watch-config", "bypass");
                try submitTestMessage(&storage, &tmp, "watch-start", "watch-start", session.slice(), "start calls");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                if (scenario == 1) try submitTestMessage(&storage, &tmp, "stream-message", "stream-message", session.slice(), "while streaming");
                try settleTwoActionsForTesting(&storage, &tmp, model, "watch-calls");
                const first = (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?.permit.binding;
                const second = (try storage.admitNextActionAttempt(.fromFree(1, true), 30_000, .{})).?.permit.binding;
                var cutoffs: [2]u64 = undefined;
                const capture = struct {
                    fn handoff(out: *u64, watch: MessageCutoff) !void {
                        out.* = watch.cutoff;
                    }
                }.handoff;
                try storage.withActionLaunchHandoff(first, null, null, &cutoffs[0], capture);
                try storage.withActionLaunchHandoff(second, null, null, &cutoffs[1], capture);
                switch (scenario) {
                    0 => {
                        try submitTestMessage(&storage, &tmp, "watch-message", "watch-message", session.slice(), "interrupt both");
                        for ([_]@TypeOf(first){ first, second }, cutoffs) |binding, cutoff| {
                            try std.testing.expect(try storage.messageAfterActionLaunch(binding, cutoff));
                            try std.testing.expect(storage.backgroundAction(.{ .live_action = .{ .session = binding.session, .action_id = binding.action_id } }, .{}) == .accepted);
                            try std.testing.expect(!try storage.messageAfterActionLaunch(binding, cutoff));
                        }
                    },
                    1 => {
                        try std.testing.expect(!try storage.messageAfterActionLaunch(first, cutoffs[0]));
                        try std.testing.expect(!try storage.messageAfterActionLaunch(second, cutoffs[1]));
                    },
                    2 => {
                        try std.testing.expect(storage.backgroundAction(.{ .live_action = .{ .session = first.session, .action_id = first.action_id } }, .{}) == .accepted);
                        _ = try storage.settleActionAttempt(first, .succeeded, "background final", .{});
                        try std.testing.expect(!try storage.messageAfterActionLaunch(second, cutoffs[1]));
                    },
                    else => unreachable,
                }
            }
        }
    }.run);
}

test "EXR-10 an Action read projects a compound Resolution as its owned parts value without walking it" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Damage = enum { none, missing_last, extra_part, wrong_identity, nested_value, private_part, manifest_bytes };
            for (std.enums.values(Damage)) |damage| {
                errdefer std.debug.print("compound Resolution damage {s} failed\n", .{@tagName(damage)});
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try store_testing.configureTestSession(&storage, "resolution-corruption-config");
                try submitTestMessage(&storage, &tmp, "resolution-corruption-input", "resolution-corruption-message", session.slice(), "run");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleTwoActionsForTesting(&storage, &tmp, model, "resolution-corruption-calls");
                var input: action_domain.ActionExecutionInput = undefined;
                const binding = (try storage.admitNextBash(.{ .free_credit = .one, .mcp_open = true }, 30_000, .{}, &input)).?.permit.binding;
                if (damage == .none) {
                    try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), "first", "starting")) == .accepted);
                    try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), "second", "雪")) == .accepted);
                }
                var text: [17][24]u8 = undefined;
                var parts: [17]store_testing.MessagePart = undefined;
                for (&parts, &text, 0..) |*part, *buffer, ordinal|
                    part.* = .{ .bytes = try std.fmt.bufPrint(buffer, "resolution part {d}", .{ordinal}) };
                try store_testing.settleTestActionParts(&storage, &tmp, binding, &parts);
                const value = try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{binding.action_id});
                switch (damage) {
                    .none => {},
                    .missing_last => try store_testing.exec(&storage, "DELETE FROM content_part WHERE content_id=?1 AND ordinal=16", .{value}),
                    .extra_part => try store_testing.exec(&storage, "INSERT INTO content_part(content_id,ordinal,part_content_id) SELECT content_id,17,part_content_id FROM content_part WHERE content_id=?1 AND ordinal=0", .{value}),
                    .wrong_identity => {
                        const first = try store_testing.queryU64(&storage, "SELECT part_content_id FROM content_part WHERE content_id=?1 AND ordinal=0", .{value});
                        try store_testing.exec(&storage, "UPDATE content_part SET part_content_id=?2 WHERE content_id=?1 AND ordinal=16", .{ value, first });
                    },
                    .nested_value => {
                        try store_testing.submitTestMessageParts(&storage, &tmp, "resolution-nested", session.slice(), &.{ .{ .bytes = "nested first" }, .{ .bytes = "nested last" } });
                        const nested = try store_testing.queryU64(&storage, "SELECT primary_content_id FROM command WHERE command_key='resolution-nested'", .{});
                        try store_testing.exec(&storage, "UPDATE content_part SET part_content_id=?2 WHERE content_id=?1 AND ordinal=16", .{ value, nested });
                    },
                    .private_part => {
                        const last = try store_testing.queryU64(&storage, "SELECT part_content_id FROM content_part WHERE content_id=?1 AND ordinal=16", .{value});
                        try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{last});
                    },
                    .manifest_bytes => try store_testing.zeroContent(&storage, "SELECT resolution_content_id FROM action_operation WHERE resolution_code IS NOT NULL"),
                }
                const length = try store_testing.queryU64(&storage, "SELECT byte_length FROM content WHERE content_id=?1", .{value});
                var result: @import("../../action_read.zig").Read = undefined;
                var request: @import("../../action_read.zig").Request = .{
                    .session = session,
                    .action_id = binding.action_id,
                    .after = if (damage == .none) 1 else 0,
                };
                try storage.readAction(&request, &result);
                try std.testing.expect(result.status == .resolved_without_window);
                const projected = result.status.resolved_without_window.content.value;
                try std.testing.expectEqual(@import("../../content_value.zig").Owner{ .action = binding.action_id }, projected.parts.owner);
                try std.testing.expectEqual(length, projected.parts.identity.length);
                if (damage == .none) {
                    try std.testing.expectEqual(@as(usize, 1), result.values.count);
                    try std.testing.expectEqual(@as(u64, 2), result.values.next);
                    try std.testing.expect(!result.values.more);
                    const item = result.values.items[0];
                    try std.testing.expectEqual(@as(u64, 2), item.ordinal);
                    try std.testing.expectEqualStrings("second", item.key.slice());
                    try std.testing.expectEqualStrings("雪", result.values.bytes[item.start..][0..item.length]);
                }
                request.offset = 1;
                try std.testing.expectError(error.InvalidCursor, storage.readAction(&request, &result));
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "an Action Resolution or value a database team deleted reads as unavailable on every route, and a private one reads as a damaged Session without fencing, fencing only a write" {
    try store_testing.forEachEngine(struct {
        const action_read = @import("../../action_read.zig");
        const Route = enum { resolution_read, resolution_history, resolution_part, value_page, value_replay };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Route)) |route| for ([_]bool{ false, true }) |private| {
                errdefer std.debug.print("route {s} private {}\n", .{ @tagName(route), private });
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "gone-session", "bypass");
                const action = try NativePromotion.promoted(&storage, &tmp, session.slice());
                var input: action_domain.ActionExecutionInput = undefined;
                const effect = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?.permit.binding;
                const handle = input.sender_handle.slice();
                var next: ?store_core.AttemptBinding = null;
                const content_id = switch (route) {
                    .resolution_read, .resolution_history, .resolution_part => id: {
                        const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                        try NativePromotion.finishModel(&storage, &tmp, current);
                        _ = try storage.settleActionAttempt(effect, .succeeded, "final words", .{});
                        if (route == .resolution_history) next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                        break :id try store_testing.queryU64(&storage, "SELECT resolution_content_id FROM action_operation WHERE action_id=?1", .{action});
                    },
                    .value_page, .value_replay => id: {
                        for ([_][]const u8{ "kept", "gone", "last" }, [_][]const u8{ "kept value", "gone value", "last value" }) |key, text|
                            try std.testing.expect((try testing_live.publishActionValue(&storage, handle, key, text)) == .accepted);
                        break :id try store_testing.queryU64(&storage, "SELECT content_id FROM action_value WHERE action_id=?1 AND publication_key='gone'", .{action});
                    },
                };
                if (private) {
                    try store_testing.exec(&storage, "UPDATE content SET private=1 WHERE content_id=?1", .{content_id});
                } else {
                    if (storage.kind() == .mysql) try store_testing.withoutForeignKeys(&storage, "UPDATE content SET head=NULL WHERE content_id=?1", .{content_id});
                    try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id=?1", .{content_id});
                }
                const result = try std.testing.allocator.create(action_read.Read);
                defer std.testing.allocator.destroy(result);
                const outcome: anyerror!void = switch (route) {
                    .resolution_read => if (storage.readAction(&.{ .session = session, .action_id = action }, result)) {
                        try std.testing.expect(result.status == .resolved_without_window);
                        try std.testing.expectEqualStrings("succeeded", result.status.resolved_without_window.code.slice());
                        try std.testing.expect(result.status.resolved_without_window.content == .unavailable);
                        try std.testing.expectError(error.InvalidCursor, storage.readAction(&.{ .session = session, .action_id = action, .offset = 1 }, result));
                    } else |err| err,
                    .resolution_history => history(&storage, next.?, action),
                    .resolution_part => if (storage.openPublicPart(session.slice(), .{ .action = action }, 0, 0)) |_| error.UnexpectedPart else |err| switch (err) {
                        error.ContentNotFound => {},
                        else => err,
                    },
                    .value_page => if (storage.readAction(&.{ .session = session, .action_id = action }, result)) {
                        try std.testing.expectEqual(@as(usize, 3), result.values.count);
                        try std.testing.expectEqual(@as(u64, 3), result.values.next);
                        for (result.values.items[0..3], [_][]const u8{ "kept", "gone", "last" }, [_][]const u8{ "kept value", "", "last value" }) |item, key, text| {
                            try std.testing.expectEqualStrings(key, item.key.slice());
                            try std.testing.expectEqual(text.len == 0, item.content == .unavailable);
                            try std.testing.expectEqualStrings(text, result.values.bytes[item.start..][0..item.length]);
                        }
                    } else |err| err,
                    .value_replay => if (testing_live.publishActionValue(&storage, handle, "gone", "gone value")) |replayed| {
                        try std.testing.expect(replayed == .accepted and replayed.accepted.replayed);
                        try std.testing.expectEqual(@as(u64, 2), replayed.accepted.ordinal);
                    } else |err| err,
                };
                if (private) try std.testing.expectError(error.SessionDamaged, outcome) else try outcome;
                try std.testing.expect(!storage.isFenced());
            };
        }

        fn history(storage: *Store, binding: store_core.AttemptBinding, action: u64) !void {
            var page: store_testing.TestingPage = undefined;
            page.open(storage, binding);
            defer page.close();
            var position: u64 = 0;
            var finals: usize = 0;
            while (try page.nextEntry(position)) |entry| {
                position = entry.position;
                if (entry.kind == .tool_results) {
                    while (try page.nextToolResult()) |_| {}
                }
                const source = entry.source_action orelse continue;
                if (source.id != action or source.ordinal() != null) continue;
                try std.testing.expect(entry.input == null and entry.content.?.stand_in != null);
                finals += 1;
            }
            try std.testing.expectEqual(@as(usize, 1), finals);
        }
    }.run);
}

test "an Action whose owner rows a database team deleted reads as gone while history keeps its admitted final and value, and an owner that disagrees still reads as a damaged Session" {
    try store_testing.forEachEngine(struct {
        const action_read = @import("../../action_read.zig");
        const Owner = enum { kept, action_deleted, session_deleted, resolution_disagrees };
        const before_results = ";Run the tool.;function_call{\"id\":\"call-item\"}|bash|call-id|{\"description\":\"Held tool\",\"cmd\":\"true\"};results[call-id=";
        const after_results = "];published words;message.final_answer{\"id\":\"answer-item\"}|content.output_text=Done.;final words";

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Owner)) |owner| {
                errdefer std.debug.print("owner {s}\n", .{@tagName(owner)});
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "gone-action-session", "bypass");
                const action = try NativePromotion.promoted(&storage, &tmp, session.slice());
                var input: action_domain.ActionExecutionInput = undefined;
                const effect = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?.permit.binding;
                try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), "progress", "published words")) == .accepted);
                const current = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try NativePromotion.finishModel(&storage, &tmp, current);
                _ = try storage.settleActionAttempt(effect, .succeeded, "final words", .{});
                const next = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM admission WHERE source_kind=4", .{}));
                switch (owner) {
                    .kept => {},
                    .action_deleted => try store_testing.handDelete(&storage, "DELETE FROM action_operation WHERE action_id=?1", .{action}),
                    .session_deleted => try store_testing.handDelete(&storage, "DELETE FROM session WHERE session_ref=?1", .{session.slice()}),
                    .resolution_disagrees => try store_testing.exec(&storage, "UPDATE action_operation SET resolution_content_id=(SELECT content_id FROM action_value WHERE action_id=?1) WHERE action_id=?1", .{action}),
                }
                if (owner == .action_deleted) try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), "progress", "published words")).accepted.replayed);
                const result = try std.testing.allocator.create(action_read.Read);
                defer std.testing.allocator.destroy(result);
                const read = storage.readAction(&.{ .session = session, .action_id = action }, result);
                var rendered: [4096]u8 = undefined;
                switch (owner) {
                    .kept => {
                        try read;
                        const request = try shared_fixtures.renderTestingRequest(&storage, next, &rendered);
                        try std.testing.expect(std.mem.startsWith(u8, request, before_results ++ "{\"action\":\"1\",\"execution\":\"background\""));
                        try std.testing.expect(std.mem.endsWith(u8, request, after_results));
                    },
                    .action_deleted => {
                        try std.testing.expectError(error.ActionNotFound, read);
                        try std.testing.expectEqualStrings(before_results ++ after_results, try shared_fixtures.renderTestingRequest(&storage, next, &rendered));
                    },
                    .session_deleted => try std.testing.expectError(error.ActionNotFound, read),
                    .resolution_disagrees => {
                        try read;
                        try std.testing.expectError(error.SessionDamaged, shared_fixtures.renderTestingRequest(&storage, next, &rendered));
                    },
                }
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

const ValueRowCounts = struct {
    content: u64,
    commands: u64,
    admissions: u64,
    values: u64,

    fn read(storage: *Store) !ValueRowCounts {
        return .{
            .content = try store_testing.queryU64(storage, "SELECT count(*) FROM content", .{}),
            .commands = try store_testing.queryU64(storage, "SELECT count(*) FROM command", .{}),
            .admissions = try store_testing.queryU64(storage, "SELECT count(*) FROM admission", .{}),
            .values = try store_testing.queryU64(storage, "SELECT count(*) FROM action_value", .{}),
        };
    }
};

test "APV-4 publication rollback leaves no partial rows" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |background| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "values-session", "bypass");
                const action_id = if (background) try NativePromotion.promoted(&storage, &tmp, session.slice()) else try NativePromotion.propose(&storage, &tmp, session.slice());
                var input: action_domain.ActionExecutionInput = undefined;
                _ = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?;
                const handle = input.sender_handle.slice();
                const before_rollback = try ValueRowCounts.read(&storage);
                try std.testing.expectError(error.InjectedCommitFailure, testing_live.publishActionValueFaulted(&storage, handle, "rollback", "rollback payload", .{ .before_commit = true }));
                try std.testing.expectEqual(before_rollback, try ValueRowCounts.read(&storage));
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value WHERE action_id=?1", .{action_id}));
            }
        }
    }.run);
}

test "APV-5 publication keys replay or conflict across sender lifecycle" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |background| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "values-session", "bypass");
                const action_id = if (background) try NativePromotion.promoted(&storage, &tmp, session.slice()) else try NativePromotion.propose(&storage, &tmp, session.slice());
                var input: action_domain.ActionExecutionInput = undefined;
                const binding = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?.permit.binding;
                const handle = input.sender_handle.slice();
                const first = try testing_live.publishActionValue(&storage, handle, "first", "one");
                try std.testing.expect(first == .accepted);
                const before_replay = try ValueRowCounts.read(&storage);
                const replay = try testing_live.publishActionValue(&storage, handle, "first", "one");
                try std.testing.expect(replay == .accepted and replay.accepted.replayed);
                try std.testing.expectEqual(action_id, replay.accepted.action_id);
                try std.testing.expectEqual(first.accepted.ordinal, replay.accepted.ordinal);
                try std.testing.expectEqual(first.accepted.admission_id, replay.accepted.admission_id);
                try std.testing.expectEqual(before_replay, try ValueRowCounts.read(&storage));
                try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "first", "different")).refused == .conflict);
                try std.testing.expectEqual(before_replay, try ValueRowCounts.read(&storage));
                if (background) {
                    for (1..32) |index| {
                        var key_buffer: [32]u8 = undefined;
                        const key = try std.fmt.bufPrint(&key_buffer, "value-{d}", .{index});
                        try std.testing.expect((try testing_live.publishActionValue(&storage, handle, key, "pending")) == .accepted);
                    }
                }
                var stop = try completeSessionStop("values-stop", session.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                const stopped_counts = try ValueRowCounts.read(&storage);
                try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "first", "one")).accepted.replayed);
                try std.testing.expectEqual(stopped_counts, try ValueRowCounts.read(&storage));
                try storage.revokeActionSender(binding);
                const retired_counts = try ValueRowCounts.read(&storage);
                try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "first", "one")).accepted.replayed);
                try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "first", "different")).refused == .conflict);
                try std.testing.expectEqual(retired_counts, try ValueRowCounts.read(&storage));
            }
            {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "values-resolved", "bypass");
                _ = try NativePromotion.promoted(&storage, &tmp, session.slice());
                var input: action_domain.ActionExecutionInput = undefined;
                const binding = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?.permit.binding;
                const handle = input.sender_handle.slice();
                const first = try testing_live.publishActionValue(&storage, handle, "saved", "value");
                try std.testing.expect(first == .accepted);
                _ = try storage.settleActionAttempt(binding, .succeeded, "done", .{});
                const resolved_counts = try ValueRowCounts.read(&storage);
                const replay = try testing_live.publishActionValue(&storage, handle, "saved", "value");
                try std.testing.expect(replay == .accepted and replay.accepted.replayed);
                try std.testing.expectEqual(first.accepted.action_id, replay.accepted.action_id);
                try std.testing.expectEqual(first.accepted.ordinal, replay.accepted.ordinal);
                try std.testing.expectEqual(first.accepted.admission_id, replay.accepted.admission_id);
                try std.testing.expectEqual(resolved_counts, try ValueRowCounts.read(&storage));
            }
        }
    }.run);
}

test "APV-12 publication receipts identify foreground and background values" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |background| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "values-session", "bypass");
                const action_id = if (background) try NativePromotion.promoted(&storage, &tmp, session.slice()) else try NativePromotion.propose(&storage, &tmp, session.slice());
                var input: action_domain.ActionExecutionInput = undefined;
                _ = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?;
                const handle = input.sender_handle.slice();
                const first = try testing_live.publishActionValue(&storage, handle, "first", "one");
                try std.testing.expect(first == .accepted);
                try std.testing.expectEqual(action_id, first.accepted.action_id);
                try std.testing.expectEqual(@as(u64, 1), first.accepted.ordinal);
                try std.testing.expectEqual(background, first.accepted.admission_id != null);
                try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT c.form FROM action_value v JOIN content c ON c.content_id=v.content_id WHERE v.action_id=?1", .{action_id}));
                try std.testing.expectEqual(@as(u64, if (background) 1 else 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value WHERE action_id=?1 AND admission_id IS NOT NULL", .{action_id}));
            }
        }
    }.run);
}

test "a publication never finishes the Action or changes its Resolution" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "values-status", "bypass");
            const action_id = try NativePromotion.propose(&storage, &tmp, session.slice());
            var input: action_domain.ActionExecutionInput = undefined;
            const binding = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?.permit.binding;
            try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), "saved", "value")) == .accepted);
            var read: @import("../../action_read.zig").Read = undefined;
            try storage.readAction(&.{ .session = session, .action_id = action_id }, &read);
            try std.testing.expect(read.status == .pending and read.status.pending == .attempted);
            _ = try storage.settleActionAttempt(binding, .succeeded, "done", .{});
            try storage.readAction(&.{ .session = session, .action_id = action_id }, &read);
            try std.testing.expectEqualStrings("succeeded", read.status.resolved.resolution.code.slice());
            try std.testing.expectEqualStrings("done", read.status.resolved.window.text.slice());
        }
    }.run);
}

test "APV-6 oversized values leave no partial rows" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |background| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "values-session", "bypass");
                const action_id = if (background) try NativePromotion.promoted(&storage, &tmp, session.slice()) else try NativePromotion.propose(&storage, &tmp, session.slice());
                var input: action_domain.ActionExecutionInput = undefined;
                _ = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?;
                const handle = input.sender_handle.slice();
                try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "first", "one")) == .accepted);
                const before_oversized = try ValueRowCounts.read(&storage);
                const oversized: [16 * 1024 + 1]u8 = @splat('x');
                try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "oversized", &oversized)).refused == .too_large);
                try std.testing.expectEqual(before_oversized, try ValueRowCounts.read(&storage));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value WHERE action_id=?1", .{action_id}));
            }
        }
    }.run);
}

test "APV-7 background backlog refuses overflow without partial rows" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "values-session", "bypass");
            const action_id = try NativePromotion.promoted(&storage, &tmp, session.slice());
            var input: action_domain.ActionExecutionInput = undefined;
            _ = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?;
            const handle = input.sender_handle.slice();
            try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "first", "one")) == .accepted);
            for (1..32) |index| {
                var key_buffer: [32]u8 = undefined;
                const key = try std.fmt.bufPrint(&key_buffer, "value-{d}", .{index});
                try std.testing.expect((try testing_live.publishActionValue(&storage, handle, key, "pending")) == .accepted);
            }
            const before_overflow = try ValueRowCounts.read(&storage);
            try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "overflow", "overflow payload")).refused == .backlog_full);
            try std.testing.expectEqual(before_overflow, try ValueRowCounts.read(&storage));
            try std.testing.expectEqual(@as(u64, 32), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value WHERE action_id=?1", .{action_id}));
        }
    }.run);
}

test "APV-8 stopped and retired senders reject new values" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |background| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "values-session", "bypass");
                const action_id = if (background) try NativePromotion.promoted(&storage, &tmp, session.slice()) else try NativePromotion.propose(&storage, &tmp, session.slice());
                var input: action_domain.ActionExecutionInput = undefined;
                const binding = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?.permit.binding;
                const handle = input.sender_handle.slice();
                try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "first", "one")) == .accepted);
                if (background) {
                    for (1..32) |index| {
                        var key_buffer: [32]u8 = undefined;
                        const key = try std.fmt.bufPrint(&key_buffer, "value-{d}", .{index});
                        try std.testing.expect((try testing_live.publishActionValue(&storage, handle, key, "pending")) == .accepted);
                    }
                }
                const before_stop = try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value WHERE action_id=?1", .{action_id});
                var stop = try completeSessionStop("values-stop", session.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                const stopped_counts = try ValueRowCounts.read(&storage);
                try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "after-stop", "stopped payload")).refused == .stopped);
                try std.testing.expectEqual(stopped_counts, try ValueRowCounts.read(&storage));
                try std.testing.expectEqual(before_stop, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value WHERE action_id=?1", .{action_id}));
                try storage.revokeActionSender(binding);
                const retired_counts = try ValueRowCounts.read(&storage);
                try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "new", "unknown payload")).refused == .unknown_handle);
                try std.testing.expectEqual(retired_counts, try ValueRowCounts.read(&storage));
            }
        }
    }.run);
}

test "APV-9 resolved Actions reject fresh publications" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "values-resolved", "bypass");
            const action_id = try NativePromotion.promoted(&storage, &tmp, session.slice());
            var input: action_domain.ActionExecutionInput = undefined;
            const binding = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?.permit.binding;
            const handle = input.sender_handle.slice();
            try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "saved", "value")) == .accepted);
            _ = try storage.settleActionAttempt(binding, .succeeded, "done", .{});
            try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "fresh", "value")).refused == .unknown_handle);
            try store_testing.exec(&storage, "UPDATE action_operation SET sender_handle=?1 WHERE action_id=?2", .{ handle, action_id });
            const resolved_counts = try ValueRowCounts.read(&storage);
            try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "fresh", "resolved payload")).refused == .resolved);
            try std.testing.expectEqual(resolved_counts, try ValueRowCounts.read(&storage));
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value WHERE action_id=?1", .{action_id}));
        }
    }.run);
}

test "action value pages preserve delivery state" {
    const action_read = @import("../../action_read.zig");
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            for ([_]bool{ false, true }) |background| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "page-session", "bypass");
                const action_id = if (background) try NativePromotion.promoted(&storage, &tmp, session.slice()) else try NativePromotion.propose(&storage, &tmp, session.slice());
                var input: action_domain.ActionExecutionInput = undefined;
                const binding = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?.permit.binding;
                for (0..20) |index| {
                    var key: [32]u8 = undefined;
                    var text: [32]u8 = undefined;
                    const k = try std.fmt.bufPrint(&key, "key-{d}", .{index});
                    const t = try std.fmt.bufPrint(&text, "value-{d}", .{index});
                    try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), k, t)) == .accepted);
                }
                const before = try ValueRowCounts.read(&storage);
                const pending = try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value v JOIN admission a ON a.admission_id=v.admission_id WHERE v.action_id=?1 AND a.turn_id IS NULL", .{action_id});
                try std.testing.expectEqual(@as(u64, if (background) 20 else 0), pending);
                const result = try std.testing.allocator.create(action_read.Read);
                defer std.testing.allocator.destroy(result);
                var after: u64 = 0;
                for (0..2) |page| {
                    try storage.readAction(&.{ .session = session, .action_id = action_id, .after = after }, result);
                    try std.testing.expectEqual(@as(usize, if (page == 0) 16 else 4), result.values.count);
                    try std.testing.expectEqual(page == 0, result.values.more);
                    for (result.values.items[0..result.values.count], 0..) |item, index| {
                        const ordinal = page * 16 + index + 1;
                        var expected_key: [32]u8 = undefined;
                        var expected_text: [32]u8 = undefined;
                        try std.testing.expectEqual(@as(u64, @intCast(ordinal)), item.ordinal);
                        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_key, "key-{d}", .{ordinal - 1}), item.key.slice());
                        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected_text, "value-{d}", .{ordinal - 1}), result.values.bytes[item.start..][0..item.length]);
                    }
                    after = result.values.next;
                }
                try std.testing.expectEqual(@as(u64, 20), after);
                try storage.readAction(&.{ .session = session, .action_id = action_id, .after = after }, result);
                try std.testing.expectEqual(@as(usize, 0), result.values.count);
                try std.testing.expectEqual(after, result.values.next);
                try std.testing.expect(!result.values.more);
                try std.testing.expectEqual(before, try ValueRowCounts.read(&storage));
                try std.testing.expectEqual(pending, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_value v JOIN admission a ON a.admission_id=v.admission_id WHERE v.action_id=?1 AND a.turn_id IS NULL", .{action_id}));
                const big = try std.testing.allocator.alloc(u8, action_read.page_bytes);
                defer std.testing.allocator.free(big);
                @memset(big, 'x');
                try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), "large", big)) == .accepted);
                try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), "unicode", "雪")) == .accepted);
                try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), "empty", "")) == .accepted);
                try storage.readAction(&.{ .session = session, .action_id = action_id, .after = 20 }, result);
                try std.testing.expectEqual(@as(usize, 1), result.values.count);
                try std.testing.expect(result.values.more);
                try std.testing.expectEqual(@as(u64, 21), result.values.next);
                try std.testing.expectEqualSlices(u8, big, result.values.bytes[0..result.values.length]);
                try storage.readAction(&.{ .session = session, .action_id = action_id, .after = 21 }, result);
                try std.testing.expectEqual(@as(usize, 2), result.values.count);
                try std.testing.expectEqualStrings("雪", result.values.bytes[0..result.values.items[0].length]);
                try std.testing.expectEqual(@as(usize, 0), result.values.items[1].length);
                try std.testing.expect(!result.values.more);
                _ = try storage.settleActionAttempt(binding, .succeeded, "final", .{});
                try storage.readAction(&.{ .session = session, .action_id = action_id, .offset = 2, .after = 21 }, result);
                try std.testing.expect(result.status == .resolved);
                try std.testing.expectEqualStrings("nal", result.status.resolved.window.text.slice());
                try std.testing.expectEqual(@as(usize, 2), result.values.count);
                var stop = try completeSessionStop("page-stop", session.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                try storage.readAction(&.{ .session = session, .action_id = action_id, .after = 21 }, result);
                try std.testing.expectEqual(@as(usize, 2), result.values.count);
                try store_testing.zeroContent(&storage, "SELECT content_id FROM action_value WHERE publication_key='unicode'");
                try std.testing.expectError(error.SessionDamaged, storage.readAction(&.{ .session = session, .action_id = action_id, .after = 21 }, result));
                try std.testing.expect(!storage.isFenced());
            }
        }
    }.run);
}

test "APV-10 Activity keeps Action values as received rows and, once applied, as user rows of their Action" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "value-provenance", "bypass");
            const peer = try shared_fixtures.configurePeerSender(&storage, "value-provenance-peer");
            const peer_send = try shared_fixtures.proposeMessageAgent(&storage, &tmp, peer.slice(), session.slice(), "visible peer");
            const action_id = try NativePromotion.promoted(&storage, &tmp, session.slice());
            var input: action_domain.ActionExecutionInput = undefined;
            const binding = (try storage.admitNextBash(.fromFree(2, true), 30_000, .{}, &input)).?.permit.binding;
            try std.testing.expectEqual(action_id, binding.action_id);
            for (0..20) |index| {
                var key_buffer: [32]u8 = undefined;
                const key = try std.fmt.bufPrint(&key_buffer, "value-{d}", .{index});
                try std.testing.expect((try testing_live.publishActionValue(&storage, input.sender_handle.slice(), key, "hidden value")) == .accepted);
            }
            for (0..20) |index| {
                var key_buffer: [32]u8 = undefined;
                const key = try std.fmt.bufPrint(&key_buffer, "visible-person-{d}", .{index});
                try submitTestMessage(&storage, &tmp, key, key, session.slice(), "visible person");
            }
            try std.testing.expect(try store_testing.sendMessage(&storage, peer_send, session.slice(), null));
            _ = try storage.settleActionAttempt(binding, .succeeded, "visible final", .{});

            var queued_request: protocol.ActivityPage = .{ .session = session, .direction = .forward, .kinds = .initOne(.received) };
            var peer_queued = false;
            var final_queued = false;
            var value_queued: usize = 0;
            var value_at: ?struct { position: u64, ordinal: u64 } = null;
            while (true) {
                const queued = try store_core.activityPageForTesting(&storage, queued_request);
                for (queued.items[0..queued.count]) |item| {
                    const message = item.value.received;
                    try std.testing.expect(message.state == .queued);
                    if (message.origin == .peer) peer_queued = true;
                    if ((message.origin == .action and message.origin.action == action_id)) {
                        if (std.mem.eql(u8, &message.content.value.identity().digest, &protocol.contentDigest("hidden value"))) {
                            value_queued += 1;
                            if (value_at == null) value_at = .{ .position = item.position, .ordinal = item.ordinal };
                        } else final_queued = true;
                    }
                }
                for (queued.items[0..queued.count]) |item| {
                    _ = try storage.openActivityContent(&.{ .session = session, .position = item.position, .ordinal = item.ordinal });
                }
                if (!queued.more) break;
                queued_request.end = queued.end;
                queued_request.position = queued.items[queued.count - 1].position;
                queued_request.ordinal = queued.items[queued.count - 1].ordinal;
            }
            try std.testing.expect(peer_queued and final_queued);
            try std.testing.expectEqual(@as(usize, 20), value_queued);
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            _ = try storage.openActivityContent(&.{ .session = session, .position = value_at.?.position, .ordinal = value_at.?.ordinal });
            const found = try std.testing.allocator.create(protocol.ActivitySearchFacts);
            defer std.testing.allocator.destroy(found);
            var search: protocol.ActivitySearch = .{ .session = session, .kinds = .initOne(.received), .limit = 4 };
            try search.query.set("hidden value");
            try storage.searchActivity(&search, found);
            try std.testing.expectEqual(@as(usize, 4), found.count);
            var value_user: ?struct { position: u64, ordinal: u64 } = null;

            for ([_]@FieldType(protocol.ActivityPage, "direction"){ .forward, .backward }) |direction| {
                var request: protocol.ActivityPage = .{ .session = session, .direction = direction, .kinds = .initMany(&.{ .admission, .received, .user }), .limit = 3 };
                var person_count: usize = 0;
                var peer_count: usize = 0;
                var final_count: usize = 0;
                var value_count: usize = 0;
                var pages: usize = 0;
                while (true) {
                    const page = try store_core.activityPageForTesting(&storage, request);
                    pages += 1;
                    for (page.items[0..page.count]) |item| {
                        const message = switch (item.value) {
                            .admission, .received, .user => |value| value,
                            else => unreachable,
                        };
                        if (item.value == .user and value_user == null and (message.origin == .action and message.origin.action == action_id) and
                            std.mem.eql(u8, &message.content.value.identity().digest, &protocol.contentDigest("hidden value"))) value_user = .{ .position = item.position, .ordinal = item.ordinal };
                        if (std.mem.eql(u8, &message.content.value.identity().digest, &protocol.contentDigest("visible person"))) person_count += 1;
                        if (message.origin == .peer) peer_count += 1;
                        if ((message.origin == .action and message.origin.action == action_id)) {
                            if (std.mem.eql(u8, &message.content.value.identity().digest, &protocol.contentDigest("hidden value"))) value_count += 1 else final_count += 1;
                        }
                    }
                    if (!page.more) break;
                    try std.testing.expectEqual(@as(usize, 3), page.count);
                    request.end = page.end;
                    request.position = page.items[page.count - 1].position;
                    request.ordinal = page.items[page.count - 1].ordinal;
                }
                try std.testing.expect(pages > 1);
                try std.testing.expectEqual(@as(usize, 40), person_count);
                try std.testing.expectEqual(@as(usize, 2), peer_count);
                try std.testing.expectEqual(@as(usize, 2), final_count);
                try std.testing.expectEqual(@as(usize, 40), value_count);
            }
            _ = try storage.openActivityContent(&.{ .session = session, .position = value_user.?.position, .ordinal = value_user.?.ordinal });
            try NativePromotion.finishModel(&storage, &tmp, model);
        }
    }.run);
}

test "a direct Bash admission keeps the leading arguments bytes it imported, new or reused" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            const Arguments = enum { short, long, reused };
            const long_arguments = "{\"cmd\":\"printf " ++ @as([3000]u8, @splat('x')) ++ "\"}";
            const long_encoded = "{\\\"cmd\\\":\\\"printf " ++ @as([3000]u8, @splat('x')) ++ "\\\"}";
            const short_encoded = "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":5678}";
            for (std.enums.values(Arguments)) |shape| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const decoded, const encoded = switch (shape) {
                    .short, .reused => .{ shared_fixtures.launch_arguments, short_encoded },
                    .long => .{ long_arguments, long_encoded },
                };
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "kept", "bypass");
                try submitTestMessage(&storage, &tmp, "input", "message", session.slice(), if (shape == .reused) decoded else "run");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const available = action_domain.Capacity.fromFree(1, false);
                _ = try storage.dispatchWork(false, available);
                var input: action_domain.ActionExecutionInput = undefined;
                var head: action_domain.ArgumentsHead = .{};
                head.keep(0, "stale");
                _ = (try shared_fixtures.settleBashKeeping(&storage, &tmp, model, available, &input, &head, encoded, decoded)).?;
                try std.testing.expectEqualStrings(decoded[0..@min(decoded.len, head.bytes.len)], head.of(input.runner.bash.arguments));
                var other = input.runner.bash.arguments;
                other.reference.digest[0] +%= 1;
                try std.testing.expectEqual(0, head.of(other).len);
            }
        }
    }.run);
}

test "direct and deferred Bash admissions refuse a reused argument stored as parts" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            for ([_]bool{ true, false }) |direct| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                defer storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "reuse", "bypass");
                const arguments = shared_fixtures.launch_arguments;
                try submitTestMessage(&storage, &tmp, "input", "message", session.slice(), arguments);
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const digest: store_testing.Blob = .{ .bytes = &protocol.contentDigest(arguments) };
                try store_testing.exec(&storage, "UPDATE content SET form=1 WHERE digest=?1", .{digest});
                try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM content WHERE digest=?1 AND form=1", .{digest}));
                const available = action_domain.Capacity.fromFree(1, false);
                _ = try storage.dispatchWork(false, available);
                var input: action_domain.ActionExecutionInput = undefined;
                const offered = if (direct) available else action_domain.Capacity.fromFree(0, false);
                const settled = shared_fixtures.settleLaunchCall(&storage, &tmp, model, offered, .{}, &input, false);
                if (direct) {
                    try std.testing.expectError(error.SessionDamaged, settled);
                } else {
                    try std.testing.expect(try settled == null);
                    try std.testing.expect(try storage.admitNextBash(available, 1234, .{}, &input) == null);
                }
                try std.testing.expect(!storage.isFenced());
                try std.testing.expectEqual(0, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE attempt_ordinal<>0", .{}));
            }
        }
    }.run);
}

test "direct and deferred Bash admissions preserve the same input and never relaunch after reopen" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            const Path = enum { direct, no_credit, bash_closed, untrusted, approval, pair };
            const available = action_domain.Capacity.fromFree(1, false);
            for (std.enums.values(Path)) |path| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var storage: Store = undefined;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                var opened = true;
                defer if (opened) storage.close() catch unreachable;
                const session = try shared_fixtures.configureTestSessionWithMode(&storage, "launch", if (path == .approval) "ask" else "bypass");
                try submitTestMessage(&storage, &tmp, "input", "message", session.slice(), "run");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                _ = try storage.dispatchWork(false, available);
                if (!case.rerun) try std.testing.expect(storage.testingLane().ready.trusted());
                var capacity = available;
                switch (path) {
                    .no_credit => capacity.free_credit = .none,
                    .bash_closed => capacity.bash_open = false,
                    .untrusted => storage.testingLane().ready.distrust(),
                    .direct, .approval, .pair => {},
                }
                var input: action_domain.ActionExecutionInput = undefined;
                const direct = try shared_fixtures.settleLaunchCall(&storage, &tmp, model, capacity, .{}, &input, path == .pair);
                if (!case.rerun or path != .direct) try std.testing.expectEqual(path == .direct, direct != null);
                if (direct == null) {
                    try std.testing.expectEqual(@as(u64, if (path == .pair) 2 else 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE attempt_ordinal=0 AND resolution_code IS NULL", .{}));
                    if (path == .approval) {
                        try std.testing.expect(try storage.admitNextBash(available, 1234, .{}, &input) == null);
                        continue;
                    }
                }
                const admission = direct orelse (try storage.admitNextBash(available, 1234, .{}, &input)).?;
                try std.testing.expectEqualDeep(admission.permit.binding, input.binding);
                try std.testing.expectEqual(model.turn_id, input.binding.turn_id);
                try std.testing.expectEqual(model.operation_id, input.binding.parent_operation_id);
                try std.testing.expectEqualStrings(session.slice(), input.session.slice());
                try std.testing.expectEqual(@as(usize, 32), input.sender_handle.slice().len);
                try std.testing.expectEqual(@as(u64, 5678), input.timeout_ms);
                try std.testing.expectEqual(admission.permit.binding.session, admission.watch.?.session);
                var cwd: [protocol.max_workspace_bytes]u8 = undefined;
                try std.testing.expectEqualStrings(try canonicalCwd(std.testing.io, &cwd), input.runner.bash.workspace.slice());
                try expectContent(&storage, input.arguments, shared_fixtures.launch_arguments);
                if (path == .pair) {
                    _ = (try storage.admitNextBash(available, 1234, .{}, &input)).?;
                    try std.testing.expectEqual(@as(u64, 1234), input.timeout_ms);
                    continue;
                }
                try std.testing.expect(try storage.nextAction(.bash, available) == null);
                try storage.close();
                opened = false;
                try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
                opened = true;
                try std.testing.expect(try storage.admitNextBash(available, 1234, .{}, &input) == null);
                try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
                try std.testing.expect(!try storage.recoverOneUncertainAction(.empty()));
                try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND attempt_ordinal=1 AND resolution_code='indeterminate'", .{admission.permit.binding.action_id}));
            }
        }
    }.run);
}

fn openRoutes(case: *const store_testing.Case, storage: *Store, tmp: *std.testing.TmpDir, lanes: bool) !void {
    if (lanes) return store_testing.testingStoreLanes(case, storage, tmp, std.testing.io);
    return store_testing.testingStore(case, storage, tmp, std.testing.io);
}

fn uncertainRoutes(case: *store_testing.Case, lanes: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openRoutes(case, &storage, &tmp, lanes);
    var opened = true;
    defer if (opened) storage.close() catch unreachable;
    const real = storage.lanes().len > 1;
    const count: u8 = if (real) @intCast(storage.lanes().len) else 2;
    const session = try store_testing.configureTestSessionHomedOn(&storage, 1, count, "route");
    try submitTestMessage(&storage, &tmp, "input", "message", session.slice(), "run");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const available = action_domain.Capacity.fromFree(1, false);
    _ = try storage.dispatchWork(false, available);
    var input: action_domain.ActionExecutionInput = undefined;
    const admission = (try shared_fixtures.settleLaunchCall(&storage, &tmp, model, available, .{}, &input, false)) orelse return error.TestUnexpectedResult;
    try std.testing.expect(try storage.nextAction(.bash, available) == null);
    try storage.close();
    opened = false;
    try openRoutes(case, &storage, &tmp, lanes);
    opened = true;
    if (real) {
        try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
        try storage.close();
        opened = false;
        try openRoutes(case, &storage, &tmp, lanes);
        opened = true;
    } else {
        const lane = storage.testingLane();
        lane.count = 2;
        defer lane.count = 1;
        const pass = try storage.recoverUncertainPassForTesting(.empty());
        try std.testing.expect(pass == .routed);
        try std.testing.expect(std.mem.eql(u8, &pass.routed, session.slice()[0..6]));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL", .{admission.permit.binding.action_id}));
        try std.testing.expectError(error.SessionOutsideLane, storage.recoverOneUncertainAction(.empty()));
        try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND resolution_code IS NULL", .{admission.permit.binding.action_id}));
        try std.testing.expect(!storage.isFenced());
        lane.count = 1;
        try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
    }
    try std.testing.expect(!try storage.recoverOneUncertainAction(.empty()));
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE action_id=?1 AND attempt_ordinal=1 AND resolution_code='indeterminate'", .{admission.permit.binding.action_id}));
}

fn publishRoutes(case: *store_testing.Case, lanes: bool) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage: Store = undefined;
    try openRoutes(case, &storage, &tmp, lanes);
    defer storage.close() catch unreachable;
    const real = storage.lanes().len > 1;
    const count: u8 = if (real) @intCast(storage.lanes().len) else 2;
    var key: [32]u8 = undefined;
    const session = for (0..64) |index| {
        const candidate = try shared_fixtures.configureTestSessionWithMode(&storage, try std.fmt.bufPrint(&key, "publish-route-{d}", .{index}), "bypass");
        if (@import("../../store_slice.zig").home(candidate.slice()[0..@import("../../session_id.zig").bytes], count) == 1) break candidate;
    } else return error.TestUnexpectedResult;
    const session_id = session.slice()[0..@import("../../session_id.zig").bytes].*;
    const other = try store_testing.configureTestSession(&storage, "publish-other");
    const other_id = other.slice()[0..@import("../../session_id.zig").bytes].*;
    _ = try NativePromotion.propose(&storage, &tmp, session.slice());
    var input: action_domain.ActionExecutionInput = undefined;
    const action = (try storage.admitNextBash(.fromFree(1, true), 1000, .{}, &input)).?.permit.binding;
    const handle = input.sender_handle.slice();
    const values = "SELECT count(*) FROM action_value WHERE action_id=?1";

    const accepted = try testing_live.publishActionValue(&storage, handle, "value", "routed");
    try std.testing.expect(accepted == .accepted and !accepted.accepted.replayed);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, values, .{action.action_id}));
    try std.testing.expect((try testing_live.publishActionValue(&storage, handle, "value", "routed")).accepted.replayed);
    try std.testing.expect((try storage.publishActionValueFrom(session_id, handle, "value", "routed", .{})).accepted.replayed);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, values, .{action.action_id}));

    try std.testing.expectEqual(.unknown_handle, (try storage.publishActionValueFrom(other_id, handle, "value", "routed", .{})).refused);
    try std.testing.expectEqual(.unknown_handle, (try testing_live.publishActionValue(&storage, "missing-handle", "value", "routed")).refused);
    try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, values, .{action.action_id}));
}

fn coldSurveyRoutes(case: *store_testing.Case, lanes: bool) !void {
    const Winner = enum { pending, gone };
    for (std.enums.values(Winner)) |winner| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var storage: Store = undefined;
        try openRoutes(case, &storage, &tmp, lanes);
        defer storage.close() catch unreachable;
        const real = storage.lanes().len > 1;
        const count: u8 = if (real) @intCast(storage.lanes().len) else 2;
        const session = try store_testing.configureTestSessionHomedOn(&storage, 1, count, "route");
        try submitTestMessage(&storage, &tmp, "input", "message", session.slice(), "run");
        const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const available = action_domain.Capacity.fromFree(1, false);
        _ = try storage.dispatchWork(false, available);
        var input: action_domain.ActionExecutionInput = undefined;
        try std.testing.expect(try shared_fixtures.settleLaunchCall(&storage, &tmp, model, action_domain.Capacity.fromFree(0, false), .{}, &input, false) == null);
        const other = try store_testing.configureTestSession(&storage, "route-other");
        try submitTestMessage(&storage, &tmp, "other-input", "other-message", other.slice(), "run");
        const other_model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
        const other_calls = [_]TestingCall{.{ .item_id = "other-item", .name = "bash", .encoded_call_id = "other-call", .decoded_call_id = "other-call", .encoded_arguments = "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":5678}", .decoded_arguments = shared_fixtures.launch_arguments }};
        try settleCallsForTesting(&storage, &tmp, other_model, "other-calls", &other_calls);
        const lane = storage.testingLane();
        lane.ready.distrust();
        if (!real) lane.count = 2;
        var routed: action_domain.ActionExecutionInput = undefined;
        const outs = [_]*action_domain.ActionExecutionInput{&routed};
        var admissions: Store.BashAdmissions = .{ .outs = &outs };
        try storage.admitBashPassForTesting(available, 1234, .{}, &admissions);
        try std.testing.expectEqualStrings(session.slice(), &admissions.routed.?.session);
        try std.testing.expect((try admissions.answers[0]) == null);
        try std.testing.expect(!storage.isFenced());
        const pick = admissions.routed.?;
        if (!real) lane.count = 1;
        switch (winner) {
            .pending => lane.ready.distrust(),
            .gone => {
                var stop = try completeSessionStop("foreign-stop", session.slice());
                try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
            },
        }
        admissions.routed = null;
        admissions.chosen = pick;
        try storage.admitBashPassForTesting(available, 1234, .{}, &admissions);
        admissions.chosen = null;
        try std.testing.expect(!storage.isFenced());
        if (winner == .gone) {
            try std.testing.expect((try admissions.answers[0]) == null);
        } else {
            const admission = (try admissions.answers[0]).?;
            try std.testing.expectEqualDeep(admission.permit.binding, routed.binding);
            try std.testing.expectEqualStrings(session.slice(), routed.session.slice());
            try std.testing.expectEqual(@as(u64, 5678), routed.timeout_ms);
        }
        var following: action_domain.ActionExecutionInput = undefined;
        const next = (try storage.admitNextBash(available, 1234, .{}, &following)).?;
        try std.testing.expectEqualDeep(next.permit.binding, following.binding);
        try std.testing.expectEqualStrings(other.slice(), following.session.slice());
    }
}

test "an uncertain-action recovery that picks a call homed on another lane hands it to that lane and writes nothing" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            try uncertainRoutes(case, false);
        }
    }.run);
}

test "a published action value reaches a call homed on another lane through that lane and writes nothing on the way" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try publishRoutes(case, false);
        }
    }.run);
}

test "a cold Bash survey hands a call homed on another lane to that lane" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            try coldSurveyRoutes(case, false);
        }
    }.run);
}

test "L1 T02a an uncertain-action recovery for a call homed on lane 1 is saved indeterminate once" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            try uncertainRoutes(case, true);
        }
    }.run);
}

test "L1 T02a a published action value for a call homed on lane 1 reaches it through lane 1" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            try publishRoutes(case, true);
        }
    }.run);
}

test "L1 T02a Bash calls pending on every home are each launched once" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const count: u8 = @intCast(storage.lanes().len);
            var sessions: [store_core.compiled_lanes]protocol.Bounded(protocol.max_session_bytes) = undefined;
            for (0..count) |home| {
                var prefix: [24]u8 = undefined;
                sessions[home] = try store_testing.configureTestSessionHomedOn(&storage, @intCast(home), count, try std.fmt.bufPrint(&prefix, "pending-{d}", .{home}));
                var file_name: [24]u8 = undefined;
                var message_key: [24]u8 = undefined;
                var call_name: [24]u8 = undefined;
                var calls_prefix: [24]u8 = undefined;
                try submitTestMessage(&storage, &tmp, try std.fmt.bufPrint(&file_name, "input-{d}", .{home}), try std.fmt.bufPrint(&message_key, "message-{d}", .{home}), sessions[home].slice(), "run");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const call_id = try std.fmt.bufPrint(&call_name, "call-{d}", .{home});
                const calls = [_]TestingCall{.{ .item_id = call_id, .name = "bash", .encoded_call_id = call_id, .decoded_call_id = call_id, .encoded_arguments = "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":5678}", .decoded_arguments = shared_fixtures.launch_arguments }};
                try settleCallsForTesting(&storage, &tmp, model, try std.fmt.bufPrint(&calls_prefix, "calls-{d}", .{home}), &calls);
            }
            const available = action_domain.Capacity.fromFree(count, false);
            var seen: [store_core.compiled_lanes]bool = @splat(false);
            for (0..count) |_| {
                var input: action_domain.ActionExecutionInput = undefined;
                _ = (try storage.admitNextBash(available, 1234, .{}, &input)).?;
                const home = for (0..count) |index| {
                    if (std.mem.eql(u8, input.session.slice(), sessions[index].slice())) break index;
                } else return error.TestUnexpectedResult;
                try std.testing.expect(!seen[home]);
                seen[home] = true;
            }
            for (seen[0..count]) |launched| try std.testing.expect(launched);
            var extra: action_domain.ActionExecutionInput = undefined;
            try std.testing.expect(try storage.admitNextBash(available, 1234, .{}, &extra) == null);
        }
    }.run);
}

test "a Bash admission plan's writes joining an open MySQL group carry the ready-set catch-up, so the ready set stays current" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun or case.engine != .mysql) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const session = try shared_fixtures.configureTestSessionWithMode(&storage, "catch-up", "bypass");
            try submitTestMessage(&storage, &tmp, "input", "message", session.slice(), "run");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            const available = action_domain.Capacity.fromFree(1, false);
            _ = try storage.dispatchWork(false, available);
            var input: action_domain.ActionExecutionInput = undefined;
            try std.testing.expect(try shared_fixtures.settleLaunchCall(&storage, &tmp, model, action_domain.Capacity.fromFree(0, false), .{}, &input, false) == null);
            _ = try storage.dispatchWork(false, available);
            try std.testing.expect(storage.testingLane().ready.current(storage.recordedGeneration()));
            const deferral = storage.queue().groupForTesting();
            defer deferral.end();
            _ = (try storage.admitNextBash(available, 1234, .{}, &input)).?;
            try std.testing.expect(storage.testingLane().ready.current(storage.recordedGeneration()));
            try storage.closeGroup();
        }
    }.run);
}

test "a picked core call's arguments are read from the content the pick names, in one content round with no identity lookup" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const sender = try shared_fixtures.configurePeerSender(&storage, "core-arguments");
            _ = try shared_fixtures.proposeMessageAgent(&storage, &tmp, sender.slice(), "k7m2qx", "hello");
            const action = (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action;
            const expected = "{\"id\":\"k7m2qx\",\"text\":\"hello\"}";
            try std.testing.expectEqual(expected.len, action.arguments.reference.length);
            var bytes: [expected.len]u8 = undefined;
            const before = storage.testing_content_work;
            try storage.readCoreArguments(&action, &bytes);
            try std.testing.expectEqual(before.rounds, storage.testing_content_work.rounds);
            try std.testing.expectEqual(before.content_rounds + 1, storage.testing_content_work.content_rounds);
            try std.testing.expectEqualStrings(expected, &bytes);
        }
    }.run);
}

test "L1 a core call's arguments read through readCoreArguments and decodeAgentMessage on each home lane, inside its open group and after commit" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun or case.engine != .mysql) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (storage.lanes().len < 2) return;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            for ([_]u8{ 1, 0 }) |home| {
                var text_buffer: [16]u8 = undefined;
                const text = try std.fmt.bufPrint(&text_buffer, "hello-{d}", .{home});
                var expected_buffer: [48]u8 = undefined;
                const expected = try std.fmt.bufPrint(&expected_buffer, "{{\"id\":\"k7m2qx\",\"text\":\"{s}\"}}", .{text});
                const reference: content_domain.ContentReference = .{ .length = expected.len, .digest = @import("../../content_string.zig").digest(expected) };
                var sender: protocol.Bounded(protocol.max_session_bytes) = undefined;
                var key_buffer: [48]u8 = undefined;
                for (0..64) |index| {
                    sender = try shared_fixtures.configurePeerSender(&storage, try std.fmt.bufPrint(&key_buffer, "core-arguments-{d}-{d}", .{ home, index }));
                    if (storage.bindToRef(sender.slice()) == &storage.lanes()[home]) break;
                } else return error.TestUnexpectedResult;
                var name_buffer: [24]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buffer, "send-task-{d}", .{home});
                try submitTestMessage(&storage, &tmp, name, name, sender.slice(), "Send the message.");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const call = try shared_fixtures.messageCall(arena.allocator(), "a", .{ .id = "k7m2qx", .text = text });
                var input: action_domain.CoreActionInput = undefined;
                input.session = sender;
                {
                    const deferral = storage.queue().groupForTesting();
                    defer deferral.end();
                    var calls_buffer: [24]u8 = undefined;
                    try settleCallsForTesting(&storage, &tmp, model, try std.fmt.bufPrint(&calls_buffer, "calls-{d}", .{home}), &.{call});
                    const location = try storage.openContent(storage.bindToRef(sender.slice()), reference);
                    input.arguments = .{ .content_id = @intCast(location.content_id), .reference = reference };
                    try expectCoreArguments(&storage, arena.allocator(), &input, expected, text);
                    try storage.closeGroup();
                }
                try expectCoreArguments(&storage, arena.allocator(), &input, expected, text);
            }
        }

        fn expectCoreArguments(storage: *Store, arena: std.mem.Allocator, input: *const action_domain.CoreActionInput, expected: []const u8, text: []const u8) !void {
            var bytes: [64]u8 = undefined;
            try storage.readCoreArguments(input, bytes[0..expected.len]);
            try std.testing.expectEqualStrings(expected, bytes[0..expected.len]);
            const message = try storage.decodeAgentMessage(arena, input.session.slice(), input.arguments);
            try std.testing.expectEqualStrings("k7m2qx", message.id.slice());
            try std.testing.expectEqualStrings(text, message.text);
        }
    }.run);
}

test "a damaged Session's message decline is left out and other core work is still selected" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            inline for (.{ "damaged", "healthy" }) |label| {
                const session = try configureTestSessionAsk(&storage, label ++ "-config");
                try submitTestMessage(&storage, &tmp, label ++ "-input", label ++ "-input", session.slice(), "run");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleTwoActionsForTesting(&storage, &tmp, binding, label ++ "-calls");
                try submitTestMessage(&storage, &tmp, label ++ "-next", label ++ "-next", session.slice(), "new instructions");
            }
            _ = try storage.dispatchWork(false, .fromFree(2, true));
            const first = (try storage.nextCoreWork(.fromFree(2, true))).?.auto_deny;
            var decline: protocol.PermissionDecisionCommand = .{ .session = first.session, .action_id = first.action_id };
            try decline.key.set("damaged-decline");
            try store_testing.handDelete(&storage, "UPDATE session_state SET detail='invalid' WHERE session_ref=?1", .{first.session.slice()});

            try std.testing.expect(storage.declineForMessage(&decline, .{}) == .session_damaged);
            try storage.leaveDamaged(first.session.slice()[0..@sizeOf(change_ring.Id)].*, "Message approval decline");
            try std.testing.expect(!storage.isFenced());
            for (0..3) |_| {
                _ = try storage.dispatchWork(false, .fromFree(2, true));
                const next = (try storage.nextCoreWork(.fromFree(2, true))).?.auto_deny;
                try std.testing.expect(!std.mem.eql(u8, next.session.slice(), first.session.slice()));
            }
        }
    }.run);
}

test "a connection leaves out a chat whose message decline can never be saved, and declines another chat's" {
    try store_testing.forEachEngine(struct {
        const Damage = enum { state, last_position, taken_key };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Damage)) |damage| try check(case, damage);
        }

        fn pick(unit: *LaneUnit) !?@FieldType(action_domain.CoreWork, "auto_deny") {
            if (!unit.lane.current()) {
                _ = try unit.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(2, true) } });
                while (!unit.advance()) unit.awaitForTesting();
                try unit.completion().survey;
            }
            _ = try unit.submit(.{ .pick_core = .fromFree(2, true) });
            while (!unit.advance()) unit.awaitForTesting();
            return (try unit.completion().core_pick orelse return null).auto_deny;
        }

        fn decline(unit: *LaneUnit, found: @FieldType(action_domain.CoreWork, "auto_deny")) !void {
            var decision: @import("../../command_input.zig").PermissionDecisionCommand = .{ .session = found.session, .action_id = found.action_id };
            try decision.key.set("decline");
            _ = try unit.submit(.{ .decline = .{ .decision = decision, .faults = .{} } });
            while (!unit.advance()) unit.awaitForTesting();
            try unit.completion().core_done;
        }

        fn check(case: *store_testing.Case, damage: Damage) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .lanes = 1 });
            defer storage.close() catch {};
            inline for (.{ "first", "second", "third" }) |label| {
                const session = try configureTestSessionAsk(&storage, label ++ "-config");
                try submitTestMessage(&storage, &tmp, label ++ "-input", label ++ "-input", session.slice(), "run");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleTwoActionsForTesting(&storage, &tmp, binding, label ++ "-calls");
                try submitTestMessage(&storage, &tmp, label ++ "-next", label ++ "-next", session.slice(), "new instructions");
            }
            storage.testing_oracles = false;
            var wake = try DispatchWake.init();
            defer wake.deinit();
            var unit: LaneUnit = .{ .lane = &storage.lanes()[0] };
            unit.attach(wake.sender());
            defer {
                unit.stop();
                unit.detach();
            }
            const first = (try pick(&unit)).?;
            switch (damage) {
                .state => try store_testing.handDelete(&storage, "UPDATE session_state SET detail='invalid' WHERE session_ref=?1", .{first.session.slice()}),
                .last_position => try store_testing.handDelete(&storage, "UPDATE session_state SET next_position=9223372036854775807 WHERE session_ref=?1", .{first.session.slice()}),
                .taken_key => {},
            }
            try decline(&unit, first);
            if (damage != .taken_key) {
                const next = (try pick(&unit)).?;
                try std.testing.expect(!std.mem.eql(u8, next.session.slice(), first.session.slice()));
            } else for (0..16) |_| {
                try decline(&unit, try pick(&unit) orelse break);
            } else return error.DispatchNeverSettled;
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a call that names another chat starts for neither, and the other chat's own call still starts" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .lanes = 1 });
            defer storage.close() catch {};
            var sessions: [2]protocol.Bounded(protocol.max_session_bytes) = undefined;
            inline for (.{ "damaged", "healthy" }, &sessions) |name, *session| {
                session.* = try shared_fixtures.configureTestSessionWithMode(&storage, name, "bypass");
                try submitTestMessage(&storage, &tmp, name ++ "-input", name ++ "-input", session.slice(), "run");
                const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCallsForTesting(&storage, &tmp, model, name ++ "-calls", &.{
                    .{ .item_id = "item", .name = "bash", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = test_bash_arguments, .decoded_arguments = test_bash_decoded },
                });
            }
            storage.testing_oracles = false;
            const lane = &storage.lanes()[0];
            _ = try storage.dispatchWork(false, .fromFree(1, true));
            try store_testing.handDelete(&storage, "UPDATE action_operation SET session_ref=?2 WHERE session_ref=?1", .{ sessions[0].slice(), sessions[1].slice() });
            lane.hand_edits.left(store_testing.engineOf(lane).totalChanges());
            lane.ready.distrust();
            var wake = try DispatchWake.init();
            defer wake.deinit();
            var unit: LaneUnit = .{ .lane = lane };
            unit.attach(wake.sender());
            defer {
                unit.stop();
                unit.detach();
            }
            var input: action_domain.ActionExecutionInput = undefined;
            var started: usize = 0;
            for (0..16) |_| {
                if (!lane.current()) {
                    _ = try unit.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(1, true) } });
                    while (!unit.advance()) unit.awaitForTesting();
                    try unit.completion().survey;
                }
                if (!try unit.pickBash(.{ .out = &input, .capacity = .fromFree(1, true), .timeout_ms = 30_000 }, .{})) break;
                while (!unit.advance()) unit.awaitForTesting();
                const next = try unit.completion().bash orelse continue;
                try std.testing.expectEqualStrings(sessions[1].slice(), &next.permit.binding.session);
                lane.finishAttempt(.of(next.permit.binding), null);
                started += 1;
            } else return error.DispatchNeverSettled;
            try std.testing.expectEqual(1, started);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a chat whose core call can never be settled is left out, and another chat's call settles" {
    try store_testing.forEachEngine(struct {
        const Write = enum { resolve_core, find_tools, settle_skill, unavailable, arguments, full_history };

        fn run(case: *store_testing.Case) !void {
            for (std.enums.values(Write)) |write| try check(case, write);
        }

        fn pick(unit: *LaneUnit) !action_domain.CoreWork {
            if (!unit.lane.current()) {
                _ = try unit.submit(.{ .survey = .{ .paused = false, .capacity = .fromFree(2, true) } });
                while (!unit.advance()) unit.awaitForTesting();
                try unit.completion().survey;
            }
            _ = try unit.submit(.{ .pick_core = .fromFree(2, true) });
            while (!unit.advance()) unit.awaitForTesting();
            return (try unit.completion().core_pick).?;
        }

        fn sessionOf(work: *const action_domain.CoreWork) []const u8 {
            return switch (work.*) {
                .action => |*call| &call.binding.session,
                .unavailable_arguments => |*call| &call.session,
                else => unreachable,
            };
        }

        fn settle(unit: *LaneUnit, write: Write, work: action_domain.CoreWork) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const captured: @import("../domain/skills.zig").Capture = .{ .invocation = "skill" };
            const words: @import("../../find_tools_words.zig").FindTools = .{};
            if (write == .arguments) return readArguments(unit, &work.action);
            _ = try unit.submit(.{ .core_write = .{ .faults = .{}, .input = switch (write) {
                .resolve_core, .full_history => .{ .resolve_core = .{ .binding = work.action.binding, .code = .succeeded, .result = "done" } },
                .find_tools => .{ .find_tools = .{ .binding = work.action.binding, .arena = arena.allocator(), .words = &words, .refusal = "refused" } },
                .settle_skill => .{ .settle_skill = .{ .binding = work.action.binding, .allocator = arena.allocator(), .captured = &captured } },
                .arguments => unreachable,
                .unavailable => .{ .unavailable = .{ .selected = work.unavailable_arguments, .code = .spawn_failed, .text = action_domain.unavailable_arguments_text } },
            } } });
            while (!unit.advance()) unit.awaitForTesting();
            try unit.completion().core_done;
        }

        fn readArguments(unit: *LaneUnit, call: *const action_domain.CoreActionInput) !void {
            var reader: ContentReader = undefined;
            reader.openReply(unit.lane.host.locate(unit.lane, call.arguments), false);
            var bytes: [64]u8 = undefined;
            _ = try unit.submit(.{ .arguments = .{ .reader = &reader, .start = 0, .into = bytes[0..@intCast(call.arguments.reference.length)] } });
            while (!unit.advance()) unit.awaitForTesting();
            if (!try unit.readable(call.binding.session, "core call arguments", unit.completion().arguments.result)) return;
            return settle(unit, .resolve_core, .{ .action = call.* });
        }

        fn check(case: *store_testing.Case, write: Write) !void {
            errdefer std.debug.print("write: {t}\n", .{write});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(case, &storage, &tmp, std.testing.io, .{ .lanes = 1 });
            defer storage.close() catch {};
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            inline for (.{ "first", "second" }) |name| {
                var configure = try completeConfiguration(name, "", workspace, "model-a");
                configure.configuration.tools = try .of(&.{"read_transcript"});
                configure.configuration.permission_mode.state = .value;
                try configure.configuration.permission_mode.value.set("bypass");
                const session = (try storage.configure(&configure, .{})).accepted.session;
                try submitTestMessage(&storage, &tmp, name ++ "-input", name ++ "-input", session.slice(), "run");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const arguments = "{\\\"chat\\\":\\\"" ++ name ++ "\\\"}";
                try settleCallsForTesting(&storage, &tmp, binding, name ++ "-calls", &.{
                    .{ .item_id = "item", .name = "read_transcript", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = arguments, .decoded_arguments = "{\"chat\":\"" ++ name ++ "\"}" },
                });
                if (write == .unavailable) try store_testing.withoutForeignKeys(&storage, "DELETE FROM content WHERE content_id IN (SELECT arguments_content_id FROM model_output_item WHERE operation_id=?1 AND call_ordinal IS NOT NULL)", .{binding.operation_id});
            }
            storage.testing_oracles = false;
            var wake = try DispatchWake.init();
            defer wake.deinit();
            var unit: LaneUnit = .{ .lane = &storage.lanes()[0] };
            unit.attach(wake.sender());
            defer {
                unit.stop();
                unit.detach();
            }
            const damaged = try pick(&unit);
            if (write == .arguments) {
                const changed: [64]u8 = @splat('x');
                const values = .{ damaged.action.arguments.content_id, store_testing.Blob{ .bytes = changed[0..@intCast(damaged.action.arguments.reference.length)] } };
                if (storage.kind() == .mysql) try store_testing.handDelete(&storage, "UPDATE content SET head=?2 WHERE content_id=?1", values) else try store_testing.handDelete(&storage, "UPDATE content SET payload=?2 WHERE content_id=?1", values);
            } else if (write == .full_history) {
                try store_testing.handDelete(&storage, "UPDATE session_state SET history_result_bytes=9223372036854775807 WHERE session_ref=?1", .{sessionOf(&damaged)});
            } else try store_testing.handDelete(&storage, "UPDATE session_state SET next_position=9223372036854775807 WHERE session_ref=?1", .{sessionOf(&damaged)});
            try settle(&unit, write, damaged);
            const healthy = try pick(&unit);
            try std.testing.expect(!std.mem.eql(u8, sessionOf(&healthy), sessionOf(&damaged)));
            try settle(&unit, write, healthy);
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE resolution_code IS NOT NULL", .{}));
            try std.testing.expectEqual(1, try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE session_ref=?1 AND resolution_code IS NOT NULL", .{sessionOf(&healthy)}));
        }
    }.run);
}

const lost_permission: [:0]const u8 = "UPDATE action_operation SET permission_revision=permission_revision+999999 WHERE session_ref=?1";

test "a core call whose permission revision is lost never starts, and another chat's does" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
            var sessions: [2]protocol.Bounded(protocol.max_session_bytes) = undefined;
            inline for (.{ "damaged", "healthy" }, &sessions) |name, *session| {
                var configure = try completeConfiguration(name, "", workspace, "model-a");
                configure.configuration.tools = try .of(&.{"read_transcript"});
                configure.configuration.permission_mode.state = .value;
                try configure.configuration.permission_mode.value.set("bypass");
                session.* = (try storage.configure(&configure, .{})).accepted.session;
                try submitTestMessage(&storage, &tmp, name ++ "-input", name ++ "-input", session.slice(), "run");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleCallsForTesting(&storage, &tmp, binding, name ++ "-calls", &.{
                    .{ .item_id = "item", .name = "read_transcript", .encoded_call_id = "call", .decoded_call_id = "call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
                });
            }
            _ = try storage.dispatchWork(false, .fromFree(2, true));
            try store_testing.handDelete(&storage, lost_permission, .{sessions[0].slice()});
            for (0..3) |_| {
                _ = try storage.dispatchWork(false, .fromFree(2, true));
                const next = (try storage.nextCoreWork(.fromFree(2, true))).?.action;
                try std.testing.expectEqualStrings(sessions[1].slice(), next.session.slice());
            }
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "dispatch work read leaves a damaged Session out and still offers another Session's work" {
    try store_testing.forEachEngine(struct {
        const Driver = enum { store_changed, store_rebuilt, units };
        const capacity: action_domain.Capacity = .fromFree(2, true);
        const damages = [_][:0]const u8{
            lost_permission,
            "DELETE FROM action_operation WHERE session_ref=?1",
            "DELETE FROM session_revision WHERE session_ref=?1",
            "UPDATE action_operation SET parent_operation_id=parent_operation_id+999999 WHERE session_ref=?1",
            "UPDATE action_operation SET session_ref='bad' WHERE session_ref=?1",
            "UPDATE action_operation SET call_ordinal=call_ordinal+999 WHERE session_ref=?1",
            "UPDATE model_call SET session_ref='bad' WHERE session_ref=?1",
            "UPDATE model_call SET turn_id=turn_id+999999 WHERE session_ref=?1",
            "UPDATE action_operation SET action_id=0 WHERE session_ref=?1",
            "UPDATE model_call SET tool_set_id=tool_set_id+999999 WHERE session_ref=?1",
            "UPDATE model_call SET resolution_code=99 WHERE session_ref=?1",
            "DELETE FROM model_output_item WHERE session_ref=?1",
            "UPDATE model_output_item SET session_ref='bad' WHERE session_ref=?1",
            "UPDATE model_output_item SET operation_id=operation_id+999999 WHERE session_ref=?1",
            "UPDATE model_output_item SET name_content_id=0 WHERE session_ref=?1 AND item_kind=3",
            "UPDATE model_output_item SET call_id_content_id=0 WHERE session_ref=?1 AND item_kind=3",
            "UPDATE model_output_item SET arguments_content_id=0 WHERE session_ref=?1 AND item_kind=3",
            "UPDATE model_output_item SET call_ordinal=call_ordinal+999 WHERE session_ref=?1 AND item_kind=3",
            "UPDATE model_output_item SET field_metadata=x'00' WHERE session_ref=?1 AND item_kind=3",
            "UPDATE turn SET operation_id=operation_id+999999 WHERE session_ref=?1",
            "UPDATE turn SET turn_id=turn_id+999999 WHERE session_ref=?1",
            "UPDATE session SET provider='' WHERE session_ref=?1",
            "UPDATE content SET digest=x'00' WHERE content_id IN (SELECT arguments_content_id FROM model_output_item WHERE session_ref=?1)",
        };

        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var failed = false;
            inline for (damages) |damage| for (std.enums.values(Driver)) |driver| {
                check(case, damage, driver) catch |err| {
                    std.debug.print("{s} {t}: {s}\n", .{ damage, driver, @errorName(err) });
                    failed = true;
                };
            };
            try std.testing.expect(!failed);
        }

        fn check(case: *store_testing.Case, comptime damage: [:0]const u8, driver: Driver) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (store_testing.refusesDamage(&storage, damage)) return;
            const damaged = try shared_fixtures.configureTestSessionWithMode(&storage, "damaged", "bypass");
            _ = try NativePromotion.propose(&storage, &tmp, damaged.slice());
            const healthy = try shared_fixtures.configureTestSessionWithMode(&storage, "healthy", "bypass");
            try submitTestMessage(&storage, &tmp, "healthy-input", "healthy-input", healthy.slice(), "run");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, binding, "healthy-calls");
            _ = try storage.dispatchWork(false, capacity);

            session_facts.HeadOracle.damaged = damaged.slice()[0..@sizeOf(change_ring.Id)].*;
            defer session_facts.HeadOracle.damaged = null;
            try store_testing.handDelete(&storage, damage, .{damaged.slice()});
            var started: Started = .{ .healthy = healthy.slice(), .damaged = damaged.slice() };
            switch (driver) {
                .units => for (storage.lanes()) |*lane| try startOnUnit(lane, &started),
                .store_changed, .store_rebuilt => {
                    const lane = storage.bindToRef(healthy.slice());
                    if (driver == .store_rebuilt) lane.ready.distrust() else {
                        lane.hand_edits.left(store_testing.engineOf(lane).totalChanges());
                        lane.ready.through = 0;
                    }
                    _ = try storage.dispatchWork(false, capacity);
                    while (try storage.admitNextActionAttempt(capacity, 30_000, .{})) |next| {
                        try started.count(next.permit.binding);
                        _ = try storage.dispatchWork(false, capacity);
                    }
                },
            }
            try std.testing.expectEqual(2, started.from_healthy);
            if (comptime std.mem.eql(u8, damage, lost_permission)) try std.testing.expectEqual(0, started.from_damaged);
            try std.testing.expect(!storage.isFenced());
        }

        const Started = struct {
            healthy: []const u8,
            damaged: []const u8,
            from_healthy: usize = 0,
            from_damaged: usize = 0,

            fn count(started: *Started, binding: attempt.ActionAttemptBinding) !void {
                if (std.mem.eql(u8, started.healthy, &binding.session)) {
                    started.from_healthy += 1;
                } else {
                    try std.testing.expectEqualStrings(started.damaged, &binding.session);
                    started.from_damaged += 1;
                }
                try std.testing.expect(started.from_healthy <= 2 and started.from_damaged <= 2);
            }
        };

        fn startOnUnit(lane: *store_core.Lane, started: *Started) !void {
            lane.ready.distrust();
            var wake = try DispatchWake.init();
            defer wake.deinit();
            var unit: LaneUnit = .{ .lane = lane };
            unit.attach(wake.sender());
            defer {
                unit.stop();
                unit.detach();
            }
            var input: action_domain.ActionExecutionInput = undefined;
            for (0..16) |_| {
                if (!lane.current()) {
                    try std.testing.expect(try unit.submit(.{ .survey = .{ .paused = false, .capacity = capacity } }));
                    while (!unit.advance()) unit.awaitForTesting();
                    try unit.completion().survey;
                }
                if (!try unit.pickBash(.{ .out = &input, .capacity = capacity, .timeout_ms = 30_000 }, .{})) return;
                while (!unit.advance()) unit.awaitForTesting();
                const next = try unit.completion().bash orelse continue;
                try started.count(next.permit.binding);
                lane.finishAttempt(.of(next.permit.binding), null);
            }
            return error.DispatchNeverSettled;
        }
    }.run);
}

test "restart recovery on every lane skips damaged Sessions and recovers the others" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            inline for (.{
                "UPDATE session SET provider='' WHERE session_ref=?1",
                "UPDATE session_state SET detail='?' WHERE session_ref=?1",
                "UPDATE session_state SET state_version=9223372036854775807 WHERE session_ref=?1",
                "DELETE FROM session WHERE session_ref=?1",
                "DELETE FROM turn WHERE session_ref=?1",
            }) |damage| {
                errdefer std.debug.print("damage: {s}\n", .{damage});
                try check(case, damage);
            }
        }

        fn check(case: *store_testing.Case, comptime damage: [:0]const u8) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (store_testing.refusesDamage(&storage, damage)) return;
            const count: u8 = @intCast(storage.lanes().len);
            const last = count - 1;
            const damaged = try store_testing.configureTestSessionHomedOn(&storage, last, count, "damaged");
            _ = try admitTestBash(&storage, &tmp, damaged.slice(), "damaged");
            const healthy = try store_testing.configureTestSessionHomedOn(&storage, last, count, "healthy");
            _ = try admitTestBash(&storage, &tmp, healthy.slice(), "healthy");

            session_facts.HeadOracle.damaged = damaged.slice()[0..@sizeOf(change_ring.Id)].*;
            defer session_facts.HeadOracle.damaged = null;
            try store_testing.handDelete(&storage, damage, .{damaged.slice()});
            for (storage.lanes()) |*lane| {
                var unit: @import("../lane_unit.zig").Unit = .{ .lane = lane };
                while (try unit.submit(.{ .recover = .{ .actions = .empty(), .models = .empty() } })) {
                    while (!unit.advance()) unit.awaitForTesting();
                    _ = try unit.completion().recovery;
                }
                try std.testing.expect(!unit.discovering());
            }
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE session_ref=?1 AND resolution_code IS NOT NULL", .{healthy.slice()}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE session_ref=?1 AND resolution_code IS NOT NULL", .{damaged.slice()}));
        }
    }.run);
}

test "uncertain Action recovery skips a damaged Session and recovers another Session's Action" {
    try store_testing.forEachEngine(struct {
        const damages = [_][:0]const u8{
            "UPDATE session SET provider='' WHERE session_ref=?1",
            "UPDATE session_state SET detail='?' WHERE session_ref=?1",
            "UPDATE model_call SET turn_id=0 WHERE session_ref=?1",
            "UPDATE model_call SET turn_id=(SELECT max(turn_id) FROM turn) WHERE session_ref=?1",
            "UPDATE session_state SET state_version=9223372036854775807 WHERE session_ref=?1",
            "UPDATE action_operation SET sender_handle='an-oversized-sender-handle-that-no-row-can-decode' WHERE session_ref=?1",
            "DELETE FROM session WHERE session_ref=?1",
            "DELETE FROM turn WHERE session_ref=?1",
        };

        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var failed = false;
            inline for (damages) |damage| {
                check(case, damage) catch |err| {
                    std.debug.print("{s}: {s}\n", .{ damage, @errorName(err) });
                    failed = true;
                };
            }
            try std.testing.expect(!failed);
        }

        fn check(case: *store_testing.Case, comptime damage: [:0]const u8) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            if (store_testing.refusesDamage(&storage, damage)) return;
            const damaged = try shared_fixtures.configureTestSessionWithMode(&storage, "damaged", "bypass");
            _ = try admitTestBash(&storage, &tmp, damaged.slice(), "damaged");
            const healthy = try shared_fixtures.configureTestSessionWithMode(&storage, "healthy", "bypass");
            _ = try admitTestBash(&storage, &tmp, healthy.slice(), "healthy");

            session_facts.HeadOracle.damaged = damaged.slice()[0..@sizeOf(change_ring.Id)].*;
            defer session_facts.HeadOracle.damaged = null;
            try store_testing.handDelete(&storage, damage, .{damaged.slice()});
            try std.testing.expect(try storage.recoverOneUncertainAction(.empty()));
            try std.testing.expect(!try storage.recoverOneUncertainAction(.empty()));
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE session_ref=?1 AND resolution_code IS NOT NULL", .{healthy.slice()}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE session_ref=?1 AND resolution_code IS NOT NULL", .{damaged.slice()}));
        }
    }.run);
}

test "restart recovery leaves a Session's later Action alone after its first Action names another Session's model call" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreLanes(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const count: u8 = @intCast(storage.lanes().len);
            const damaged = try store_testing.configureTestSessionHomedOn(&storage, count - 1, count, "damaged");
            try submitTestMessage(&storage, &tmp, "two-message", "two-message", damaged.slice(), "run");
            const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, model, "two-metadata", &.{ .{
                .item_id = "first-item",
                .name = "bash",
                .encoded_call_id = "first-call",
                .decoded_call_id = "first-call",
                .encoded_arguments = test_bash_arguments,
                .decoded_arguments = test_bash_decoded,
            }, .{
                .item_id = "second-item",
                .name = "bash",
                .encoded_call_id = "second-call",
                .decoded_call_id = "second-call",
                .encoded_arguments = test_bash_arguments,
                .decoded_arguments = test_bash_decoded,
            } });
            for (0..2) |_| _ = (try storage.admitNextActionAttempt(.fromFree(2, true), 30_000, .{})).?;
            const healthy = try store_testing.configureTestSessionHomedOn(&storage, count - 1, count, "healthy");
            _ = try admitTestBash(&storage, &tmp, healthy.slice(), "healthy");

            session_facts.HeadOracle.damaged = damaged.slice()[0..@sizeOf(change_ring.Id)].*;
            defer session_facts.HeadOracle.damaged = null;
            try store_testing.handDelete(&storage, "UPDATE action_operation SET parent_operation_id=(SELECT max(operation_id) FROM model_call),call_ordinal=7 WHERE session_ref=?1 AND call_ordinal=0", .{damaged.slice()});
            for (storage.lanes()) |*lane| {
                lane.hand_edits.finished();
                lane.ready.distrust();
                var unit: @import("../lane_unit.zig").Unit = .{ .lane = lane };
                while (try unit.submit(.{ .recover = .{ .actions = .empty(), .models = .empty() } })) {
                    while (!unit.advance()) unit.awaitForTesting();
                    _ = try unit.completion().recovery;
                }
                try std.testing.expect(!unit.discovering());
            }
            try std.testing.expect(!storage.isFenced());
            try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE session_ref=?1 AND resolution_code IS NOT NULL", .{healthy.slice()}));
            try std.testing.expectEqual(@as(u64, 0), try store_testing.queryU64(&storage, "SELECT count(*) FROM action_operation WHERE session_ref=?1 AND resolution_code IS NOT NULL", .{damaged.slice()}));
        }
    }.run);
}

test "a chat that lost one of its reply's calls, or is marked to continue too early, holds up no other chat and continues no Turn" {
    try store_testing.forEachEngine(struct {
        const lost_first: [:0]const u8 = "DELETE FROM action_operation WHERE session_ref=?1 AND call_ordinal=0";
        const lost_second: [:0]const u8 = "DELETE FROM action_operation WHERE session_ref=?1 AND call_ordinal=1";
        const continues: [:0]const u8 = "UPDATE session_state SET turn_continues=1 WHERE session_ref=?1";
        const Reading = enum { rebuilt, changed, stale_pick };

        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            inline for (.{ lost_first, lost_second, continues }) |damage| {
                for (std.enums.values(Reading)) |reading| try check(case, damage, reading);
            }
        }

        fn check(case: *store_testing.Case, comptime damage: [:0]const u8, reading: Reading) !void {
            errdefer std.debug.print("{s} {t}\n", .{ damage, reading });
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            var sessions: [2]protocol.Bounded(protocol.max_session_bytes) = undefined;
            inline for (.{ "damaged", "healthy" }, &sessions) |name, *session| {
                session.* = try shared_fixtures.configureTestSessionWithMode(&storage, name, "bypass");
                try submitTestMessage(&storage, &tmp, name ++ "-input", name ++ "-input", session.slice(), "run");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                try settleTwoActionsForTesting(&storage, &tmp, binding, name ++ "-calls");
            }
            const capacity: action_domain.Capacity = .fromFree(1, true);
            _ = try storage.dispatchWork(false, capacity);
            session_facts.HeadOracle.damaged = sessions[0].slice()[0..@sizeOf(change_ring.Id)].*;
            defer session_facts.HeadOracle.damaged = null;
            try store_testing.handDelete(&storage, damage, .{sessions[0].slice()});
            readAgain(storage.bindToRef(sessions[0].slice()), reading);
            const most_damaged: usize = if (damage.ptr == continues.ptr) 2 else 1;
            var started: [2]usize = @splat(0);
            while (true) {
                try std.testing.expect(!(try storage.dispatchWork(false, capacity)).tool_continuation);
                const next = (try storage.admitNextActionAttempt(capacity, 30_000, .{})) orelse break;
                started[@intFromBool(std.mem.eql(u8, sessions[1].slice(), &next.permit.binding.session))] += 1;
                try std.testing.expect(started[0] <= most_damaged and started[1] <= 2);
            }
            try std.testing.expectEqual(2, started[1]);
            try std.testing.expect(try storage.admitNextModelAttempt(.{}) == null);
            try std.testing.expect(!storage.isFenced());
        }

        fn readAgain(lane: *store_core.Lane, reading: Reading) void {
            if (reading == .rebuilt) return lane.ready.distrust();
            lane.hand_edits.left(store_testing.engineOf(lane).totalChanges());
            if (reading == .changed) lane.ready.through = 0;
        }
    }.run);
}

test "a core call that is gone or cannot be read gives way at once, and another chat's Bash call still starts" {
    try store_testing.forEachEngine(struct {
        const unreadable: [:0]const u8 = "DELETE FROM session_revision WHERE session_ref=?1";
        const gone: [:0]const u8 = "DELETE FROM action_operation WHERE session_ref=?1";

        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            for ([_]bool{ false, true }) |rebuild| try check(case, unreadable, rebuild);
            try check(case, gone, false);
        }

        fn check(case: *store_testing.Case, comptime damage: [:0]const u8, rebuild: bool) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const target = try store_testing.configureTestSession(&storage, "target");
            const damaged = try shared_fixtures.configurePeerSender(&storage, "sender");
            _ = try shared_fixtures.proposeMessageAgentCalls(&storage, &tmp, damaged.slice(), &.{.{ .id = target.slice(), .text = "one" }});
            const healthy = try shared_fixtures.configureTestSessionWithMode(&storage, "healthy", "bypass");
            _ = try NativePromotion.propose(&storage, &tmp, healthy.slice());
            const capacity: action_domain.Capacity = .fromFree(1, true);
            _ = try storage.dispatchWork(false, capacity);
            const id = damaged.slice()[0..@sizeOf(change_ring.Id)].*;
            session_facts.HeadOracle.damaged = id;
            defer session_facts.HeadOracle.damaged = null;
            try store_testing.handDelete(&storage, damage, .{damaged.slice()});
            const lane = storage.bindToRef(damaged.slice());
            lane.hand_edits.left(store_testing.engineOf(lane).totalChanges());
            if (rebuild) lane.ready.distrust();
            _ = try storage.dispatchWork(false, capacity);
            try std.testing.expect(try storage.nextCoreWork(capacity) == null);
            try std.testing.expect(!lane.eligible(.core) and lane.eligible(.bash));
            try std.testing.expectEqual(damage.ptr == unreadable.ptr, lane.ready.leftOut().contains(id));
            _ = try storage.dispatchWork(false, capacity);
            const next = (try storage.admitNextActionAttempt(capacity, 30_000, .{})).?;
            try std.testing.expectEqualStrings(healthy.slice(), &next.permit.binding.session);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}

test "a Store call waits while another thread's call drives its lane" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            if (case.rerun) return;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const Publishing = struct {
                fn run(db: *Store, answer: *anyerror!void) void {
                    answer.* = for (0..200) |_| {
                        const result = testing_live.publishActionValue(db, "missing-handle", "value", "text") catch |err| break err;
                        if (result != .refused) break error.UnexpectedPublication;
                    } else {};
                }
            };
            var published: anyerror!void = error.NoAnswer;
            {
                const other = try std.Thread.spawn(.{}, Publishing.run, .{ &storage, &published });
                defer other.join();
                for (0..200) |_| try std.testing.expect(try storage.nextAction(.bash, .{ .free_credit = .one, .mcp_open = false }) == null);
            }
            try published;
        }
    }.run);
}
