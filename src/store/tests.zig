const std = @import("std");
const named_scratch = @import("../named_scratch.zig");
const protocol = @import("../protocol.zig");
const wire_request = @import("../wire_request.zig");
const tool_defs = @import("../tools.zig");
const tool_set_domain = @import("domain/tool_set.zig");

pub fn expectToolSetNames(storage: *Store, set: u64, names: []const []const u8) !void {
    try std.testing.expectEqual(@as(u64, @intCast(names.len)), try store_testing.queryU64(storage, "SELECT count(*) FROM tool_set_member WHERE tool_set_id=?1", .{set}));
    for (names) |name| try std.testing.expectEqual(@as(u64, 1), try store_testing.queryU64(storage, "SELECT count(*) FROM tool_set_member member JOIN tool_record tool ON tool.tool_record_id=member.tool_record_id WHERE member.tool_set_id=?1 AND tool.name=?2", .{ set, name }));
}

pub fn testingHostToolRecords(comptime extras: []const tool_defs.Record) [tool_defs.built_in_tool_set.records.len + extras.len]tool_defs.Record {
    var records = tool_defs.built_in_tool_set.records[0..tool_defs.built_in_tool_set.records.len].* ++ extras[0..extras.len].*;
    const count: u32 = @intCast(records.len);
    const heap_levels = comptime std.math.log2_int_ceil(u32, count);
    @setEvalBranchQuota(comptime 1000 + count * heap_levels * tool_defs.max_name_bytes);
    std.sort.heap(tool_defs.Record, &records, {}, struct {
        fn lessThan(_: void, left: tool_defs.Record, right: tool_defs.Record) bool {
            return std.mem.lessThan(u8, left.name, right.name);
        }
    }.lessThan);
    return records;
}
const model_capability = @import("../model_capability.zig");
const product_defaults = @import("../product_defaults.zig");
const output_format = @import("../output_format.zig");
const output_decode = @import("../output_decode.zig");
const retry_policy = @import("../retry_policy.zig");
const change_ring = @import("../change_ring.zig");
const store_core = @import("Store.zig");
const store_access = @import("access.zig");
const transition = @import("transition.zig");
const rsql = @import("rsql.zig");
const Store = store_core.Store;
const action_domain = @import("domain/action.zig");
const command_domain = @import("domain/command.zig");
const configuration_domain = @import("domain/configuration.zig");
const operation_effort = @import("domain/operation_effort.zig");
const content_domain = @import("domain/content.zig");
const historical_domain = @import("domain/historical.zig");
const model_admission_domain = @import("domain/model_admission.zig");
const model_settlement_domain = @import("domain/model_settlement.zig");
const reads_domain = @import("domain/reads.zig");
const report_domain = @import("domain/report.zig");
const session_list_read_domain = @import("domain/session_list_read.zig");
const session_list_reply = @import("../session_list_reply.zig");
const session_report = @import("../session_report.zig");
const session_report_read_domain = @import("domain/session_report_read.zig");
const session_report_reply = @import("../session_report_reply.zig");
const store_schema = @import("schema.zig");
const store_testing = @import("testing.zig");
const turn_domain = @import("domain/turn.zig");
const AcceptedMessage = command_domain.AcceptedMessage;
const ActionAttemptBinding = action_domain.ActionAttemptBinding;
const ActionSettlement = action_domain.ActionSettlement;
const ActiveOperationFilter = action_domain.ActiveOperationFilter;
const AttemptAdmission = model_admission_domain.AttemptAdmission;
const AttemptBinding = store_core.AttemptBinding;
const ActionExecutionInput = action_domain.ActionExecutionInput;
const ConfigurationContentAction = configuration_domain.ConfigurationContentAction;
const ConfigurationUpdatePlan = configuration_domain.ConfigurationUpdatePlan;
const ConfigureReply = configuration_domain.ConfigureReply;
const ContentReader = content_domain.ContentReader;
const ContentReference = content_domain.ContentReference;
const ControlTracePhase = store_core.ControlTracePhase;
const CurrentConfiguration = configuration_domain.CurrentConfiguration;
const Faults = store_core.Faults;
const HistoricalContent = historical_domain.HistoricalContent;
const HistoricalEntry = historical_domain.HistoricalEntry;
const HistoricalEntryKind = historical_domain.HistoricalEntryKind;
const TestingReader = store_testing.TestingReader;
const HistoricalSettings = historical_domain.HistoricalSettings;
const TestingPage = store_testing.TestingPage;
const MessageReply = command_domain.MessageReply;
const ModelAdmissionKind = model_admission_domain.ModelAdmissionKind;
const ModelFailure = model_settlement_domain.ModelFailure;
const ModelInterruptionReply = command_domain.ModelInterruptionReply;
const ModelOperationKind = historical_domain.ModelOperationKind;
const OutputItemKind = historical_domain.OutputItemKind;
const OutputMetadataWriter = store_testing.OutputMetadataWriter;
const PermissionDecisionReply = command_domain.PermissionDecisionReply;
const SessionReport = report_domain.SessionReport;
const ScratchBudget = @import("../ScratchBudget.zig");
const SessionStopReply = command_domain.SessionStopReply;
const SettlementTracePhase = store_core.SettlementTracePhase;
const TestingAnswerPart = store_testing.TestingAnswerPart;
const TurnOutcome = turn_domain.TurnOutcome;
const ValidatedOutput = model_settlement_domain.ValidatedOutput;
const answerTestTurn = store_testing.answerTestTurn;
const canonicalCwd = store_testing.canonicalCwd;
const completeConfiguration = store_testing.completeConfiguration;
const completeMessage = store_testing.completeMessage;
const configureTestSession = store_testing.configureTestSession;
const empty_active_context = action_domain.empty_active_context;
const pending_message_count_sql = command_domain.pending_message_count_sql;
const retry_admission_page_rows = model_admission_domain.retry_admission_page_rows;
const retry_admission_select_sql = model_admission_domain.retry_admission_select_sql;
const runnable_selection_sql = model_admission_domain.runnable_selection_sql;
const schema_version = store_schema.schema_version;
const session_stop_cutoff_sql = command_domain.session_stop_cutoff_sql;
const settleCompactionForTesting = store_testing.settleCompactionForTesting;
const settleItemsForTesting = store_testing.settleItemsForTesting;
const submitTestMessage = store_testing.submitTestMessage;
const testingPublicProjection = store_testing.testingPublicProjection;
const testing_absent_model_evidence = store_testing.testing_absent_model_evidence;
const tool_continuation_selection = model_admission_domain.tool_continuation_selection;

const output_metadata_record_bytes = output_format.output_metadata_record_bytes;

test {
    _ = @import("creator_tests.zig");
    _ = @import("domain/configuration.zig");
    _ = @import("domain/session_facts.zig");
    _ = @import("domain/session_obligation.zig");
    _ = @import("domain/session_inbox.zig");
    _ = @import("domain/readiness.zig");
    _ = @import("rsql.zig");
    _ = @import("column_rules_tests.zig");
    _ = @import("rule_probe_tests.zig");
    _ = @import("check_run.zig");
    _ = @import("gone.zig");
    _ = @import("schema.zig");
    _ = @import("access.zig");
    _ = @import("queue.zig");
    _ = @import("syncer.zig");
    _ = @import("ticket_timing.zig");
}

pub fn testSettings(view: *TestingPage) !HistoricalSettings {
    var settings: HistoricalSettings = undefined;
    try view.settings(&settings);
    return settings;
}

pub fn testingContent(tmp: *std.testing.TmpDir, name: []const u8, fill: u8, length: usize) !wire_request.ContentField {
    const file = try tmp.dir.createFile(std.testing.io, name, .{ .read = true });
    errdefer file.close(std.testing.io);
    var buffer: [protocol.content_window_bytes]u8 = undefined;
    @memset(&buffer, fill);
    var remaining = length;
    var hash = protocol.contentHasher();
    while (remaining != 0) {
        const count = @min(remaining, buffer.len);
        try file.writeStreamingAll(std.testing.io, buffer[0..count]);
        hash.update(buffer[0..count]);
        remaining -= count;
    }
    try file.sync(std.testing.io);
    return .{
        .state = .value,
        .file = file,
        .length = length,
        .digest = hash.finalResult(),
    };
}

pub fn testingBytesContent(tmp: *std.testing.TmpDir, name: []const u8, bytes: []const u8) !wire_request.ContentField {
    const file = try tmp.dir.createFile(std.testing.io, name, .{ .read = true });
    errdefer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, bytes);
    try file.sync(std.testing.io);
    return .{
        .state = .value,
        .file = file,
        .length = bytes.len,
        .digest = protocol.contentDigest(bytes),
    };
}

pub fn testingContentReference(storage: *Store, content_id: u64) !ContentReference {
    const entry = try store_core.enter(storage, .none);
    defer entry.release();
    var a: reads_domain.ReadAccess = .open(&entry);
    defer a.deinit();
    var row: content_domain.content_metadata.Row = undefined;
    a.read(content_domain.content_metadata, .{ .content_id = content_id }, &row);
    try a.run();
    return .{ .length = row.byte_length, .digest = row.digest };
}

pub fn touchForTesting(storage: *Store, session: []const u8) !void {
    const workspace = try store_testing.queryU64(storage, "SELECT workspace_key FROM session WHERE session_ref=?1", .{session});
    storage.touchedSessions().touch(session, workspace);
}

pub fn admitRetryForTesting(storage: *Store) !?AttemptAdmission {
    return storage.tryAdmitNextModelRetry(ActiveOperationFilter.empty(), .{}, null);
}

pub fn completeSessionStop(key: []const u8, session_ref: []const u8) !protocol.SessionStopCommand {
    var command: protocol.SessionStopCommand = .{};
    try command.key.set(key);
    try command.session.set(session_ref);
    return command;
}

pub fn conflictingStop(storage: *Store) !@import("domain/peer.zig").Envelope {
    const parent = try configureTestSession(storage, "stop-parent");
    const child = try configureTestSession(storage, "stop-child");
    try store_testing.attach(storage, parent.slice(), child.slice());
    var stop = try completeSessionStop("stop-conflict", parent.slice());
    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
    const mail = (try storage.nextDelivery()).?;
    try std.testing.expect(storage.receiveStop(&mail, .{}) == .applied);
    try store_testing.exec(storage, "UPDATE command SET input_digest=X'0000000000000000000000000000000000000000000000000000000000000000' WHERE command_key=?1", .{mail.key.slice()});
    return mail;
}

pub fn completeModelInterruption(
    key: []const u8,
    session_ref: []const u8,
    binding: AttemptBinding,
) !protocol.ModelInterruptionCommand {
    var command: protocol.ModelInterruptionCommand = .{};
    try command.key.set(key);
    try command.session.set(session_ref);
    command.turn_id = binding.turn_id;
    command.operation_id = binding.operation_id;
    return command;
}

pub fn expectActivityOutcome(storage: *Store, session: []const u8, binding: AttemptBinding, ending: protocol.TurnEnding, code: []const u8) !void {
    var request: protocol.ActivityPage = .{ .direction = .backward };
    try request.session.set(session);
    const page = try store_core.activityPageForTesting(storage, request);
    try std.testing.expect(page.count != 0 and page.items[0].value == .turn_ended);
    const outcome = page.items[0].value.turn_ended;
    try std.testing.expectEqual(binding.turn_id, outcome.turn);
    try std.testing.expectEqual(binding.operation_id, outcome.operation);
    try std.testing.expectEqual(ending, outcome.ending);
    try std.testing.expectEqualStrings(code, outcome.code.slice());
    try std.testing.expectEqual(page.end, page.items[0].position);
}

pub fn configureTestSessionAsk(
    storage: *Store,
    key: []const u8,
) !protocol.Bounded(protocol.max_session_bytes) {
    return configureTestSessionWithMode(storage, key, "ask");
}

pub fn configureTestSessionWithMode(
    storage: *Store,
    key: []const u8,
    mode: []const u8,
) !protocol.Bounded(protocol.max_session_bytes) {
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var command = try completeConfiguration(key, "", workspace, "model-a");
    command.configuration.tools.state = .value;
    command.configuration.tools = try .of(&.{"bash"});
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set(mode);
    const reply = try storage.configure(&command, .{});
    try std.testing.expect(reply == .accepted);
    return reply.accepted.session;
}

pub fn proposeBash(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, arguments: []const u8) !u64 {
    var key_buffer: [64]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buffer, "task-{s}", .{session});
    try submitTestMessage(storage, tmp, "input", key, session, "Run the tool.");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    const encoded = try std.json.Stringify.valueAlloc(std.testing.allocator, arguments, .{});
    defer std.testing.allocator.free(encoded);
    try settleCallsForTesting(storage, tmp, model, "calls", &.{.{
        .item_id = "call-item",
        .name = "bash",
        .encoded_call_id = "call-id",
        .decoded_call_id = "call-id",
        .encoded_arguments = encoded[1 .. encoded.len - 1],
        .decoded_arguments = arguments,
    }});
    return store_testing.queryU64(storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1", .{model.operation_id});
}

pub fn configurePeerSender(
    storage: *Store,
    key: []const u8,
) !protocol.Bounded(protocol.max_session_bytes) {
    var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
    const workspace = try canonicalCwd(std.testing.io, &workspace_buffer);
    var command = try completeConfiguration(key, "", workspace, "model-a");
    command.configuration.tools = try .of(&.{ "bash", "message_agent" });
    command.configuration.permission_mode.state = .value;
    try command.configuration.permission_mode.value.set("bypass");
    const reply = try storage.configure(&command, .{});
    try std.testing.expect(reply == .accepted);
    return reply.accepted.session;
}

pub const ClaimedMail = struct {
    const peer = @import("domain/peer.zig");

    pub const Guards = error{StaleActionAttemptBinding};
    binding: ActionAttemptBinding,
    outbox: u64,
    facts: action_domain.core_facts.Result = null,

    pub fn step(self: *ClaimedMail, r: anytype, ran: u32) !TestingAsk {
        const binding = self.binding;
        if (ran == 0) {
            const names: action_domain.CoreNames = .of();
            r.read(action_domain.core_facts, names.args(.{ .action_id = binding.action_id, .parent_operation_id = binding.parent_operation_id, .turn_id = binding.turn_id }), &self.facts);
            return .round;
        }
        try action_domain.claimPeerAction(r, binding, self.facts.?.session, self.outbox);
        return .commit;
    }

    pub fn seed(storage: *Store, binding: ActionAttemptBinding, outbox: u64) !void {
        try store_testing.exec(storage, "INSERT INTO session_outbox(sender_ref,sender_seq,target_ref,target_seq,outbox_id,origin_ref,origin_seq,cause_position,kind) " ++
            "SELECT s.session_ref,s.created_seq,s.session_ref,s.created_seq,?2,s.session_ref,s.created_seq,a.action_id,'message' " ++
            "FROM session s JOIN action_operation a ON a.session_ref=s.session_ref WHERE a.action_id=?1", .{ binding.action_id, outbox });
        const entry = try store_core.enter(storage, .none);
        defer entry.release();
        var claim: ClaimedMail = .{ .binding = binding, .outbox = outbox };
        try TestingScript(ClaimedMail).run(&entry, &claim);
    }

    pub fn reply(mail: *const peer.Envelope, accepted: bool) !command_domain.AcknowledgeDelivery.Input {
        return .{
            .mail = mail,
            .reply = .{ .accepted = accepted, .present = true, .reply_code = try protocol.Bounded(32).from(if (accepted) "delivered" else "session_archiving") },
        };
    }
};

pub const TestMessage = struct { id: []const u8, text: []const u8 };

pub fn messageCall(arena: std.mem.Allocator, id: []const u8, message: TestMessage) !TestingCall {
    const decoded = try std.json.Stringify.valueAlloc(arena, message, .{});
    const quoted = try std.json.Stringify.valueAlloc(arena, decoded, .{});
    return .{ .item_id = id, .name = "message_agent", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = quoted[1 .. quoted.len - 1], .decoded_arguments = decoded };
}

pub fn proposeMessageAgentCalls(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    sender: []const u8,
    messages: []const TestMessage,
) !ActionAttemptBinding {
    var key_buffer: [96]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buffer, "send-task-{s}", .{sender});
    try store_testing.submitTestMessage(storage, tmp, key, key, sender, "Send the message.");
    const model = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var calls: [4]TestingCall = undefined;
    const ids = [_][]const u8{ "a", "b", "c", "d" };
    for (messages, 0..) |message, index| calls[index] = try messageCall(arena.allocator(), ids[index], message);
    try settleCallsForTesting(storage, tmp, model, "send-calls", calls[0..messages.len]);
    return nextMessageAgent(storage);
}

pub fn nextMessageAgent(storage: *Store) !ActionAttemptBinding {
    return (try storage.nextCoreWork(.{ .free_credit = .one, .mcp_open = true })).?.action.binding;
}

pub fn proposeMessageAgent(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    sender: []const u8,
    target: []const u8,
    text: []const u8,
) !ActionAttemptBinding {
    return proposeMessageAgentCalls(storage, tmp, sender, &.{.{ .id = target, .text = text }});
}

pub const TestingCall = struct {
    item_id: []const u8,
    name: []const u8,
    encoded_call_id: []const u8,
    decoded_call_id: []const u8,
    encoded_arguments: []const u8,
    decoded_arguments: []const u8,
};

pub fn settleCallsForTesting(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    binding: AttemptBinding,
    file_prefix: []const u8,
    calls: []const TestingCall,
) !void {
    return settleCallsForTestingWithFaults(storage, tmp, binding, file_prefix, calls, .{}, null);
}

pub fn settleCallsForTestingWithFaults(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    binding: AttemptBinding,
    file_prefix: []const u8,
    calls: []const TestingCall,
    faults: Faults,
    usage_json: ?[]const u8,
) !void {
    _ = try settleCalls(storage, tmp, binding, file_prefix, calls, faults, usage_json, null, null);
}

pub fn settleImportedCallsForTesting(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    binding: AttemptBinding,
    file_prefix: []const u8,
    calls: []const TestingCall,
    item: @import("domain/model_settlement.zig").ImportedItem,
) !void {
    _ = try settleCalls(storage, tmp, binding, file_prefix, calls, .{}, null, item, null);
}

const TestingLaunch = struct { capacity: action_domain.Capacity, input: *action_domain.ActionExecutionInput, head: ?*action_domain.ArgumentsHead = null };

pub const launch_arguments = "{\"description\":\"Run\",\"cmd\":\"true\",\"timeout_ms\":5678}";

pub fn settleLaunchCall(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, capacity: action_domain.Capacity, faults: Faults, input: *action_domain.ActionExecutionInput, pair: bool) !?action_domain.ActionAttemptAdmission {
    const calls = [_]TestingCall{
        .{ .item_id = "launch-item", .name = "bash", .encoded_call_id = "launch-call", .decoded_call_id = "launch-call", .encoded_arguments = "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":5678}", .decoded_arguments = launch_arguments },
        .{ .item_id = "other-item", .name = "bash", .encoded_call_id = "other-call", .decoded_call_id = "other-call", .encoded_arguments = "{\\\"description\\\":\\\"Run\\\",\\\"cmd\\\":\\\"true\\\"}", .decoded_arguments = "{\"description\":\"Run\",\"cmd\":\"true\"}" },
    };
    return settleCalls(storage, tmp, binding, "launch", calls[0..if (pair) @as(usize, 2) else 1], faults, null, null, .{ .capacity = capacity, .input = input });
}

pub fn settleBashKeeping(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, capacity: action_domain.Capacity, input: *action_domain.ActionExecutionInput, head: *action_domain.ArgumentsHead, encoded: []const u8, decoded: []const u8) !?action_domain.ActionAttemptAdmission {
    const call: TestingCall = .{ .item_id = "kept-item", .name = "bash", .encoded_call_id = "kept-call", .decoded_call_id = "kept-call", .encoded_arguments = encoded, .decoded_arguments = decoded };
    return settleCalls(storage, tmp, binding, "kept", &.{call}, .{}, null, null, .{ .capacity = capacity, .input = input, .head = head });
}

fn settleCalls(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    binding: AttemptBinding,
    file_prefix: []const u8,
    calls: []const TestingCall,
    faults: Faults,
    usage_json: ?[]const u8,
    imported: ?@import("domain/model_settlement.zig").ImportedItem,
    launch: ?TestingLaunch,
) !?action_domain.ActionAttemptAdmission {
    var capacity: usize = if (usage_json) |bytes| bytes.len else 0;
    for (calls) |call| capacity += 128 + 6 * (call.item_id.len + call.name.len) +
        call.encoded_call_id.len + call.encoded_arguments.len;
    const source_buffer = try std.testing.allocator.alloc(u8, capacity);
    defer std.testing.allocator.free(source_buffer);
    const ranges = try std.testing.allocator.alloc([2]u64, calls.len);
    defer std.testing.allocator.free(ranges);
    var source_writer = std.Io.Writer.fixed(source_buffer);
    for (calls, ranges) |call, *range| {
        const item_start = source_writer.end;
        try source_writer.writeAll("{\"type\":\"function_call\",\"id\":");
        try std.json.Stringify.value(call.item_id, .{}, &source_writer);
        try source_writer.writeAll(",\"name\":");
        try std.json.Stringify.value(call.name, .{}, &source_writer);
        try source_writer.print(",\"call_id\":\"{s}\",\"arguments\":\"{s}\"}}", .{ call.encoded_call_id, call.encoded_arguments });
        range.* = .{ item_start, source_writer.end - item_start };
    }
    if (usage_json) |bytes| {
        try source_writer.writeAll(bytes);
    }
    const source_bytes = source_writer.buffered();
    var source_name: [64]u8 = undefined;
    const source = try tmp.dir.createFile(std.testing.io, try std.fmt.bufPrint(&source_name, "{s}-source", .{file_prefix}), .{ .read = true });
    defer source.close(std.testing.io);
    try source.writeStreamingAll(std.testing.io, source_bytes);
    try source.sync(std.testing.io);
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root_buffer);
    var metadata_used: std.atomic.Value(u64) = .init(0);
    var retained_metadata: ?named_scratch.Owner = null;
    var metadata = try OutputMetadataWriter.init(
        std.testing.io,
        root_buffer[0..root_length],
        file_prefix,
        .{ .used = &metadata_used, .limit = try std.math.mul(u64, calls.len + 1, 64 * output_metadata_record_bytes) },
        .{},
        &retained_metadata,
    );
    defer metadata.deinit();
    for (ranges, 0..) |range, ordinal| {
        const record = try output_decode.recordItemForTesting(&metadata, source, range[0], range[1], ordinal, .assistant_response);
        std.debug.assert(record.kind == .function_call);
    }
    if (usage_json) |bytes| {
        const start = source_bytes.len - bytes.len;
        try metadata.append(&.{
            .tag = .usage,
            .start = start,
            .length = bytes.len,
            .content_digest = protocol.contentDigest(bytes),
            .usage = try output_decode.readUsageForTesting(std.testing.io, source, start, bytes.len),
        });
    }
    try metadata.sealForRead();
    const output: ValidatedOutput = .{
        .source = source,
        .source_length = source_bytes.len,
        .metadata = metadata.file,
        .item_count = calls.len,
        .call_count = calls.len,
        .answer_length = 0,
        .answer_digest = protocol.contentDigest(""),
        .response_id = .{},
        .model_evidence = testing_absent_model_evidence,
        .request_id = .{},
    };
    if (launch) |offer| {
        var head: action_domain.ArgumentsHead = .{};
        return storage.settleModelSuccessForBash(binding, &output, faults, offer.capacity, 1234, offer.input, offer.head orelse &head);
    }
    if (imported) |item| try storage.settleImportedOperation(binding, &output, item, faults) else try storage.settleModelSuccess(binding, &output, faults);
    return null;
}

pub fn settleTwoActionsForTesting(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    binding: AttemptBinding,
    file_prefix: []const u8,
) !void {
    const calls = [_]TestingCall{
        .{
            .item_id = "item-1",
            .name = "bash",
            .encoded_call_id = "call\\nA",
            .decoded_call_id = "call\nA",
            .encoded_arguments = "{\\\"description\\\":\\\"Run first command\\\",\\\"cmd\\\":\\\"one\\\",\\\"timeout_ms\\\":null}",
            .decoded_arguments = "{\"description\":\"Run first command\",\"cmd\":\"one\",\"timeout_ms\":null}",
        },
        .{
            .item_id = "item-2",
            .name = "bash",
            .encoded_call_id = "call-B",
            .decoded_call_id = "call-B",
            .encoded_arguments = "{\\\"description\\\":\\\"Run second command\\\",\\\"cmd\\\":\\\"two\\\",\\\"timeout_ms\\\":null}",
            .decoded_arguments = "{\"description\":\"Run second command\",\"cmd\":\"two\",\"timeout_ms\":null}",
        },
    };
    try settleCallsForTesting(storage, tmp, binding, file_prefix, &calls);
}

pub fn expectContent(storage: *Store, reference: ContentReference, expected: []const u8) !void {
    var reader: ContentReader = undefined;
    reader.open(try storage.openContent(reference));
    defer reader.close();
    var actual: [128]u8 = undefined;
    var offset: usize = 0;
    while (offset < expected.len) {
        const count = try reader.read(offset, &actual);
        try std.testing.expect(count > 0);
        try std.testing.expect(count <= expected.len - offset);
        try std.testing.expectEqualStrings(expected[offset..][0..count], actual[0..count]);
        offset += count;
    }
    try std.testing.expectEqual(@as(usize, 0), try reader.read(offset, &actual));
}

pub const TestingReportAction = struct {
    action: []const u8,
    call_ordinal: []const u8,
    permission_revision: []const u8,
    authorization: []const u8,
};

pub const TestingResolvedAction = struct {
    action: []const u8,
    call_ordinal: []const u8,
    code: []const u8,
    acceptance_position: []const u8,
    result: TestingContentReference,
};

pub const TestingContentReference = struct {
    bytes: []const u8,
    sha256: []const u8,
};

pub const TestingRejectedCall = struct {
    call_ordinal: []const u8,
    code: []const u8,
    acceptance_position: []const u8,
    result: TestingContentReference,
    name: TestingContentReference,
    call_id: TestingContentReference,
    arguments: TestingContentReference,
};

pub const TestingSessionReport = struct {
    actions: struct {
        count: []const u8,
        unresolved: []TestingReportAction,
        resolved: []TestingResolvedAction,
    },
    rejected_calls: struct {
        count: []const u8,
        items: []TestingRejectedCall,
    },
};

pub fn testingSessionReport(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    session_ref: []const u8,
    limit: u64,
) ![]u8 {
    return testingSessionReportWithProfile(storage, tmp, session_ref, limit, .current);
}

pub fn testingSessionReportWithProfile(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    session_ref: []const u8,
    limit: u64,
    profile: protocol.ReportProfile,
) ![]u8 {
    return testingSessionReportWithExecution(storage, tmp, session_ref, limit, profile, .{
        .dispatch_fenced = false,
        .custody_occupied = 0,
        .scratch_used_bytes = 0,
    });
}

pub fn testingSessionReportWithExecution(
    storage: *Store,
    tmp: *std.testing.TmpDir,
    session_ref: []const u8,
    limit: u64,
    profile: protocol.ReportProfile,
    execution: session_report.Execution,
) ![]u8 {
    var root: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root);
    var used = std.atomic.Value(u64).init(0);
    var report = try testingCaptureSessionReport(storage, session_ref, .{
        .scratch_path = root[0..root_length],
        .scratch_budget = .{ .used = &used, .limit = limit },
        .request_number = 1,
        .profile = profile,
        .execution = execution,
    });
    const bytes = try std.testing.allocator.alloc(u8, @intCast(report.length));
    errdefer std.testing.allocator.free(bytes);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = try report.read(offset, bytes[offset..@min(bytes.len, offset + SessionReport.read_window_bytes)]);
        if (count == 0) return error.ShortReportRead;
        offset += count;
    }
    report.deinit();
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    return bytes;
}

pub fn checkSessionReportsForTesting(context: anytype) !void {
    const Fixture = struct {
        fn run(engine: *store_testing.Case, checker: @TypeOf(context)) !void {
            const Profiles = struct {
                fn check(sink: @TypeOf(context), storage: *Store, tmp: *std.testing.TmpDir, session: []const u8) !void {
                    inline for (.{ protocol.ReportProfile.current, protocol.ReportProfile.full }) |profile| {
                        const bytes = try testingSessionReportWithProfile(storage, tmp, session, 1024 * 1024, profile);
                        defer std.testing.allocator.free(bytes);
                        try sink.report(bytes);
                    }
                }
            };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(engine, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            try Profiles.check(checker, &storage, &tmp, "aaaaaa");
            const session = try configureTestSessionAsk(&storage, "schema-config");
            try Profiles.check(checker, &storage, &tmp, session.slice());
            try store_testing.answerTestTurn(&storage, &tmp, session.slice(), "schema-answer", &.{.{ .encoded = "done", .decoded = "done" }});
            try Profiles.check(checker, &storage, &tmp, session.slice());
            try store_testing.submitTestMessage(&storage, &tmp, "schema-message", "schema-message", session.slice(), "propose");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleTwoActionsForTesting(&storage, &tmp, binding, "schema-calls");
            const active = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
            defer std.testing.allocator.free(active);
            const active_json = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, active, .{});
            defer active_json.deinit();
            const unresolved = active_json.value.object.get("actions").?.object.get("unresolved").?.array.items;
            try std.testing.expectEqual(@as(usize, 2), unresolved.len);
            try std.testing.expectEqualStrings("approval", active_json.value.object.get("work").?.object.get("state").?.object.get("kind").?.string);
            try Profiles.check(checker, &storage, &tmp, session.slice());
            var deny: protocol.PermissionDecisionCommand = .{ .action_id = try std.fmt.parseInt(u64, unresolved[0].object.get("action").?.string, 10), .decision = .deny };
            try deny.key.set("schema-deny");
            try deny.session.set(session.slice());
            try std.testing.expect(storage.decidePermission(&deny, .{}) == .accepted);
            try Profiles.check(checker, &storage, &tmp, session.slice());
            try mcp(engine, checker, Profiles);
        }

        fn mcp(engine: *store_testing.Case, checker: @TypeOf(context), comptime Profiles: type) !void {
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
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStoreWith(engine, &storage, &tmp, std.testing.io, .{ .host_tool_set = &host_tool_set });
            defer storage.close() catch unreachable;
            var workspace_buffer: [protocol.max_workspace_bytes]u8 = undefined;
            var command = try completeConfiguration("schema-mcp", "", try canonicalCwd(std.testing.io, &workspace_buffer), "model-a");
            command.configuration.tools = try .of(&.{"fetch_page"});
            const configured = try storage.configure(&command, .{});
            try std.testing.expect(configured == .accepted);
            const session = configured.accepted.session;
            try submitTestMessage(&storage, &tmp, "schema-mcp-input", "schema-mcp-key", session.slice(), "fetch a page");
            const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
            try settleCallsForTesting(&storage, &tmp, binding, "schema-mcp-calls", &.{
                .{ .item_id = "mcp-item", .name = "fetch_page", .encoded_call_id = "mcp-call", .decoded_call_id = "mcp-call", .encoded_arguments = "{}", .decoded_arguments = "{}" },
            });
            const pending = try testingSessionReport(&storage, &tmp, session.slice(), 1024 * 1024);
            defer std.testing.allocator.free(pending);
            const json = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, pending, .{});
            defer json.deinit();
            const unresolved = json.value.object.get("actions").?.object.get("unresolved").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), unresolved.len);
            try std.testing.expectEqualStrings("fetch_page", unresolved[0].object.get("tool").?.string);
            try std.testing.expectEqualStrings("docs", unresolved[0].object.get("server").?.string);
            try Profiles.check(checker, &storage, &tmp, session.slice());
        }
    };
    inline for (comptime std.enums.values(store_testing.Engine)) |engine| {
        if (engine != .mysql or try @import("mysql_testing.zig").available()) {
            var case: store_testing.Case = .{ .engine = engine };
            try Fixture.run(&case, context);
        }
    }
}

pub const TestingReportReply = session_report_reply.Reply(report_domain.SessionReportCapture);

pub const TestingReportOptions = struct {
    scratch_path: []const u8,
    scratch_budget: ScratchBudget,
    request_number: u64,
    profile: protocol.ReportProfile = .current,
    execution: session_report.Execution,
    fail_unlink: bool = false,
};

pub fn testingCaptureSessionReport(storage: *Store, session_ref: []const u8, options: TestingReportOptions) !SessionReport {
    var capture: report_domain.SessionReportCapture = .{ .io = storage.io, .writer = null, .budget = options.scratch_budget };
    try capture.create(options.scratch_path, options.request_number, options.fail_unlink);
    errdefer capture.deinit();
    var reply: TestingReportReply = .{ .capture = &capture, .execution = options.execution };
    try storage.readSessionReport(session_ref, options.profile, &reply);
    return capture.seal();
}

pub const TestingListReply = session_list_reply.Reply(report_domain.SessionReportCapture);

pub fn testingSessionListReport(storage: *Store, request: *const protocol.ListSessions, scratch_path: []const u8, budget: ScratchBudget, request_number: u64) !SessionReport {
    try request.validate();
    var capture: report_domain.SessionReportCapture = .{ .io = storage.io, .writer = null, .budget = budget };
    try capture.create(scratch_path, request_number, false);
    errdefer capture.deinit();
    var reply: TestingListReply = .{ .capture = &capture };
    var pages: session_list_read_domain.Scratch = undefined;
    try storage.readSessionList(request, &reply, &pages);
    return capture.seal();
}

pub fn testingSessionList(storage: *Store, tmp: *std.testing.TmpDir, request: protocol.ListSessions, used: *std.atomic.Value(u64), request_number: u64) ![]u8 {
    var root: [protocol.max_store_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &root);
    var report = try testingSessionListReport(storage, &request, root[0..length], .{ .used = used, .limit = 1024 * 1024 }, request_number);
    defer report.deinit();
    const bytes = try std.testing.allocator.alloc(u8, @intCast(report.length));
    errdefer std.testing.allocator.free(bytes);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = try report.read(offset, bytes[offset..@min(bytes.len, offset + SessionReport.read_window_bytes)]);
        if (count == 0) return error.ShortReportRead;
        offset += count;
    }
    return bytes;
}

pub const TestingListing = struct {
    delta: protocol.ListDelta,
    since: protocol.SinceToken,
    references: [protocol.session_list_page_size]change_ring.Id = undefined,
    count: usize = 0,
    next: ?protocol.ListSessions = null,

    pub fn read(storage: *Store, tmp: *std.testing.TmpDir, request: protocol.ListSessions) !TestingListing {
        var used = std.atomic.Value(u64).init(0);
        const bytes = try testingSessionList(storage, tmp, request, &used, 1);
        defer std.testing.allocator.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
        defer parsed.deinit();
        const object = parsed.value.object;
        var result: TestingListing = .{
            .delta = std.meta.stringToEnum(protocol.ListDelta, object.get("delta").?.string).?,
            .since = try protocol.SinceToken.parse(object.get("since").?.string),
        };
        for (object.get("sessions").?.array.items) |row| {
            const version = try protocol.SinceToken.parse(row.object.get("read_version").?.string);
            try std.testing.expectEqualDeep(protocol.SinceToken{ .instance = storage.instance, .generation = storage.commitGeneration() }, version);
            result.references[result.count] = row.object.get("reference").?.string[0..protocol.session_id_bytes].*;
            result.count += 1;
        }
        if (object.get("next").? == .object) {
            const next = object.get("next").?.object;
            var continued: protocol.ListSessions = .{ .workspace = request.workspace };
            if (next.get("through")) |through| {
                continued.since = request.since;
                continued.changed = .{ .through = try std.fmt.parseInt(u64, through.string, 10), .after_reference = next.get("after_reference").?.string[0..protocol.session_id_bytes].* };
            } else {
                continued.after = try std.fmt.parseInt(u64, next.get("after").?.string, 10);
                continued.ceiling = try std.fmt.parseInt(u64, next.get("ceiling").?.string, 10);
            }
            result.next = continued;
        }
        return result;
    }

    pub fn expectReferences(self: *const TestingListing, expected: []const change_ring.Id) !void {
        try std.testing.expectEqual(expected.len, self.count);
        for (expected, self.references[0..self.count]) |*want, *got| try std.testing.expectEqualStrings(want, got);
    }
};

pub fn testingIdLess(_: void, left: change_ring.Id, right: change_ring.Id) bool {
    return std.mem.order(u8, &left, &right) == .lt;
}

pub const TestingAsk = enum { round, commit, done };

pub fn TestingScript(comptime Body: type) type {
    return struct {
        const Self = @This();
        pub const rounds = transition.rounds(.{ .round = .{.paged} });
        pub const round_budget = 1;
        pub const commit: transition.Commit = .transaction;
        pub const pass: transition.Pass = if (@hasDecl(Body, "pass")) Body.pass else .ordinary;
        pub const begin: ?rounds.At = .round;
        pub const Input = *Body;
        pub const Result = void;
        pub const Ordinary = error{};
        pub const Guards = Body.Guards;
        pub const Declined = error{};

        input: Input,
        ran: u32 = 0,

        pub fn step(t: *Self, r: *transition.Round(Self), ran: ?rounds.At) !transition.Next(Self) {
            if (ran != null) t.ran += 1;
            return switch (try t.input.step(r, t.ran)) {
                .round => .{ .round = .round },
                .commit => .commit,
                .done => .{ .done = {} },
            };
        }

        pub fn committed(_: *const Self) Result {}

        pub fn failed(t: *Self) void {
            if (comptime @hasDecl(Body, "failed")) t.input.failed();
        }

        pub fn run(entry: *const store_core.Entry, body: *Body) !void {
            var t: Self = .{ .input = body };
            return transition.run(entry, Self, &t, .{});
        }
    };
}

pub const TestingReservation = struct {
    const creation = @import("domain/creation.zig");
    const peer = @import("domain/peer.zig");
    const wire = @import("../content_custody.zig");
    pub const task = "inspect the build";

    pub const Guards = error{ SessionUpdateFailed, StaleActionAttemptBinding };
    configuring: TestingConfiguring(struct {}),
    publish: bool = false,
    source: creation.Source,
    command_key: []const u8,
    digest: [32]u8,
    action: ?creation.Action = null,
    message: ?*const wire.ContentField = null,
    bound: *const skills_fixture_domain.Bound = &.{},
    text: content_domain.Import = undefined,
    task_id: ?u64 = null,
    importing: skills_fixture_domain.ImportingBound = undefined,
    key: creation.Key = undefined,

    pub fn step(self: *TestingReservation, r: anytype, ran: u32) !TestingAsk {
        const Saving = @import("domain/content_parts.zig").Saving;
        const preparing = &self.configuring;
        if (ran == 0) r.resetDeclarations();
        if (preparing.frozen == null) {
            if (try preparing.step(r, ran) == .round) return .round;
            try std.testing.expect(preparing.frozen != null);
            self.importing = try .init(r.declarationArena(), self.bound);
            if (self.source != .configure) {
                self.text = if (self.message) |field| content_domain.sealedIdentity(field) else .ofBytes(task, false);
                content_domain.lookup(r, &self.text);
                return .round;
            }
        } else if (self.task_id == null) {
            self.task_id = if (self.message) |field|
                try Saving.saveSealed(r, preparing.storage.io, &self.text, field, r.faults())
            else
                try Saving.saveBytes(r, &self.text, task, r.faults());
        } else try self.importing.save(r, r.faults());
        if (self.importing.lookupNext(r)) return .round;
        const parent = &preparing.reads.inherited;
        const request = try preparing.frozen.?.reservation(r.declarationArena(), .{
            .sender = .{ .ref = parent.head.ref, .seq = parent.created_seq.get() },
            .outbox_id = try r.identity(.outbox_id),
            .source = self.source,
            .command_key = self.command_key,
            .input_digest = self.digest,
            .task_content_id = self.task_id,
            .action = self.action,
            .captures = self.importing.captures.items,
        });
        self.key = request.key;
        if (self.publish) {
            _ = try command_domain.queueCreate(r, parent.head, request);
            if (request.action) |action| try action_domain.claimPeerAction(r, .{
                .action_id = action.action_id,
                .parent_operation_id = action.parent_operation_id,
                .turn_id = action.turn_id,
            }, parent.head, request.key.outbox_id);
        } else try creation.save(r, request);
        return .commit;
    }

    pub fn prepare(self: *TestingReservation) void {
        if (self.configuring.reserved_ref == null) self.configuring.reserved_ref = "v948er".*;
        self.configuring.parent_creation = switch (self.source) {
            .configure, .message => .configure,
            .attached_agent => .attached_agent,
            .standalone_agent => .standalone_agent,
        };
    }

    pub fn post(self: *TestingReservation) !peer.Envelope {
        self.prepare();
        self.publish = true;
        const storage = self.configuring.storage;
        {
            const entry = try store_core.enter(storage, .none);
            defer entry.release();
            try TestingScript(TestingReservation).run(&entry, self);
        }
        const mail = (try storage.nextDeliveryOnPair(try address(self.key))).?;
        try std.testing.expectEqual(.create, mail.row.kind);
        try std.testing.expectEqualDeep(self.key, try command_domain.CreateIdentity.mailKey(&mail));
        try std.testing.expect(!mail.needsEnding());
        return mail;
    }

    pub const address = command_domain.createAddress;

    pub fn postConfigure(storage: *Store) !peer.Envelope {
        const parent = try store_testing.configureTestSession(storage, "parent");
        return postClient(storage, parent.slice(), .configure, "v948er".*);
    }

    pub fn postClient(storage: *Store, parent: []const u8, source: creation.Source, ref: [6]u8) !peer.Envelope {
        var spec = try testingAgentSpec(&.{}, "ask");
        spec.parent.state = .value;
        try spec.parent.value.set(parent);
        const key: []const u8 = if (source == .configure) "request" else "client-message";
        const configure: wire.ConfigureCommand = .{ .configuration = spec, .key = try .from(key) };
        const message: wire.MessageCommand = .{
            .configuration = spec,
            .key = try .from(key),
            .text = .{ .state = .value, .borrowed = task.ptr, .length = task.len, .digest = @import("../content_string.zig").digest(task) },
        };
        const client: Store.ClientCreation = .{ .input = if (source == .configure) .{ .configure = .{ .command = &configure } } else .{ .message = .{ .command = &message } } };
        return postPrepared(storage, &client, ref, null);
    }

    pub fn postPrepared(storage: *Store, client: *const Store.ClientCreation, ref: ?[6]u8, meter: ?*RoundMeter) !peer.Envelope {
        const posted = try storage.queue().run(postHeld, .{ storage, client, ref, meter });
        return (try storage.nextDeliveryOnPair(posted)).?;
    }

    fn postHeld(storage: *Store, client: *const Store.ClientCreation, ref: ?[6]u8, meter: ?*RoundMeter) !peer.Address {
        var plan: command_domain.CreatePlan = undefined;
        var reply: Store.ClientCreation.Reply = undefined;
        if (meter) |m| m.start();
        try std.testing.expect(try Store.CreateForTesting.prepareClient(storage, client, &plan) == null);
        if (meter) |m| {
            if (client.input == .configure) try m.stop(.prepareClient);
            m.start();
        }
        if (ref) |candidate| plan.discovery.candidate = candidate;
        try Store.CreateForTesting.publishClient(storage, client, &plan, &reply, .{});
        if (meter) |m| try m.stop(if (client.input == .configure) .publishClient else .publishMessage);
        return plan.queued orelse error.ExpectedCreation;
    }
};

pub fn TestingConfiguring(comptime Check: type) type {
    return struct {
        const Self = @This();
        pub const Guards = error{SessionUpdateFailed};

        storage: *Store,
        session: []const u8,
        configuration: *const @FieldType(wire_request.ConfigureCommand, "configuration"),
        check: Check = .{},
        reserved_ref: @FieldType(configuration_domain.Request, "reserved_ref") = null,
        parent_creation: configuration_domain.ParentCreation = .configure,
        initial_skills: ?*const skills_fixture_domain.Initial = null,
        receipt: @FieldType(configuration_domain.Request, "receipt") = null,
        frozen: ?*const configuration_domain.Creation = null,
        reads: *configuration_domain.ConfigurationReads = undefined,
        saved: tool_set_domain.SavedSelection = undefined,
        plan: *const configuration_domain.ValidatedConfiguration = undefined,
        at: union(enum) {
            prepare,
            validate: ?configuration_domain.ValidationRound,
            apply: ?configuration_domain.ApplyRound,
            written,
        } = .prepare,

        pub fn step(b: *Self, r: anytype, _: u32) !TestingAsk {
            const request: configuration_domain.Request = .{
                .io = b.storage.io,
                .declarations = r.declarationArena(),
                .tools = b.storage.hostTools(),
                .served = b.storage.servedSet(),
                .session = b.session,
                .configuration = b.configuration,
                .initial_skills = b.initial_skills,
                .parent_creation = b.parent_creation,
                .reserved_ref = b.reserved_ref,
                .receipt = b.receipt,
                .saved = &b.saved,
            };
            while (true) switch (b.at) {
                .prepare => {
                    b.reads = &r.configuring().reads;
                    try configuration_domain.prepareConfiguration(r, b.session, b.configuration, b.reads, b.storage.hostTools(), .local);
                    b.at = .{ .validate = null };
                    return .round;
                },
                .validate => |ran| switch (try configuration_domain.validateStep(r, &request, b.reads, ran)) {
                    .round => |next| {
                        b.at = .{ .validate = next };
                        return .round;
                    },
                    .rejected => return error.TestUnexpectedResult,
                    .ready => |plan| {
                        b.plan = plan;
                        if (comptime @hasDecl(Check, "ready")) try b.check.ready(plan, b.reads);
                        b.at = .{ .apply = null };
                    },
                },
                .apply => |ran| switch (try configuration_domain.applyStep(r, &request, r.faults(), b.reads, ran)) {
                    .round => |next| {
                        b.at = .{ .apply = next };
                        return .round;
                    },
                    .frozen => |creation| {
                        b.frozen = creation;
                        return .done;
                    },
                    .accepted => |applied| {
                        if (comptime @hasDecl(Check, "applied")) try b.check.applied(b.plan, b.reads, applied);
                        b.at = .written;
                        return .round;
                    },
                },
                .written => return .done,
            };
        }
    };
}

pub const TestingRound = struct {
    pub const head = rsql.Read(.{
        .sql = "SELECT " ++ rsql.sessionHeadColumnsOf("session") ++ " FROM session JOIN session_state session_state ON session_state.session_ref=session.session_ref WHERE session.session_ref=?1",
        .Args = struct { session_ref: []const u8 },
        .Row = struct { head: rsql.SessionHead },
        .cardinality = .one,
    });
    pub const insert_content = rsql.Write(.{
        .sql = "INSERT INTO content(content_id,digest,byte_length,payload,private) VALUES(?1,?2,?3,zeroblob(?3),0)",
        .Args = struct { content_id: u64, digest: [32]u8, length: u64 },
        .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
    });
    pub const date_session = rsql.Write(.{
        .sql = "UPDATE session SET label=label WHERE session_ref=@session(?1) AND revision=?2",
        .Args = struct { session: rsql.SessionHead, revision: u64 },
        .expect = .{ .exact = .{ .rows = 1, .otherwise = error.TestingGuard } },
    });
};

pub const TestingListRow = struct {
    parsed: std.json.Parsed(std.json.Value),
    row: std.json.Value,

    pub fn deinit(self: *TestingListRow) void {
        self.parsed.deinit();
    }

    pub fn get(self: *const TestingListRow, path: []const []const u8) std.json.Value {
        var value = self.row;
        for (path) |name| value = value.object.get(name).?;
        return value;
    }

    pub fn number(self: *const TestingListRow, path: []const []const u8) !u64 {
        return std.fmt.parseInt(u64, self.get(path).string, 10);
    }
};

pub fn testingListRow(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8) !TestingListRow {
    var used = std.atomic.Value(u64).init(0);
    const bytes = try testingSessionList(storage, tmp, .{}, &used, 77);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    for (parsed.value.object.get("sessions").?.array.items) |row| {
        if (std.mem.eql(u8, row.object.get("reference").?.string, session)) return .{ .parsed = parsed, .row = row };
    }
    return error.TestUnexpectedResult;
}

pub fn expectOneWork(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, kind: []const u8) !u64 {
    const bytes = try testingSessionReport(storage, tmp, session, 1024 * 1024);
    defer std.testing.allocator.free(bytes);
    var report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer report.deinit();
    const work = report.value.object.get("work").?.object;
    const state = work.get("state").?.object;
    try std.testing.expectEqualStrings(kind, state.get("kind").?.string);
    var current: [protocol.WorkStateJson.max_json_bytes]u8 = undefined;
    var current_writer: std.Io.Writer = .fixed(&current);
    try std.json.Stringify.value(work.get("state").?, .{}, &current_writer);

    var request: protocol.ActivityPage = .{};
    try request.session.set(session);
    const page = try store_core.activityPageForTesting(storage, request);
    if (page.work.work.state == .retrying or page.work.work.state == .pending)
        try std.testing.expect(page.token == null);
    var paged: [protocol.WorkStateJson.max_json_bytes]u8 = undefined;
    var paged_writer: std.Io.Writer = .fixed(&paged);
    try (protocol.WorkStateJson{ .state = page.work.work.state }).writeJson(&paged_writer);
    try std.testing.expectEqualStrings(current_writer.buffered(), paged_writer.buffered());
    inline for (.{ "turn", "operation", "first_action" }) |name| {
        const value = work.get(name).?;
        const expected: ?u64 = if (value == .null) null else try std.fmt.parseInt(u64, value.string, 10);
        try std.testing.expectEqual(expected, @field(page.work.work, name));
    }
    return page.work.work.state.since();
}

pub fn refreshFrontierForTesting(storage: *Store, session: []const u8) !void {
    return refreshFrontiersForTesting(storage, &.{session});
}

pub fn refreshFrontiersForTesting(storage: *Store, sessions: []const []const u8) !void {
    std.debug.assert(sessions.len > 0 and sessions.len <= 8);
    const Refresh = struct {
        pub const Guards = error{};
        const head = rsql.Read(.{
            .sql = "SELECT " ++ rsql.sessionHeadColumnsOf("session") ++ " FROM session JOIN session_state session_state ON session_state.session_ref=session.session_ref WHERE session.session_ref=?1",
            .Args = struct { session: []const u8 },
            .Row = struct { session: rsql.SessionHead },
            .cardinality = .optional,
        });
        refs: []const []const u8,
        rows: [8]head.Result = undefined,

        pub fn step(b: *@This(), r: anytype, ran: u32) !TestingAsk {
            if (ran == 0) {
                for (b.refs, b.rows[0..b.refs.len]) |ref, *row| r.read(head, .{ .session = ref }, row);
                return .round;
            }
            for (b.rows[0..b.refs.len]) |row| r.obligationsChanged((row orelse return error.CorruptStore).session);
            return .commit;
        }
    };
    const entry = try store_core.enter(storage, .none);
    defer entry.release();
    var refresh: Refresh = .{ .refs = sessions };
    return entry.finishTransaction(store_core.Ordinary.none, .{}, TestingScript(Refresh).run(&entry, &refresh));
}

pub fn settleMessagesForTesting(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, comptime count: usize, same_text: bool, repeat_at: ?usize) !void {
    var buffers: [count][128]u8 = undefined;
    var items: [count][]const u8 = undefined;
    var answer_buffer: [32]u8 = undefined;
    var answer: []const u8 = "";
    for (&buffers, &items, 0..) |*buffer, *item, index| {
        const id = if (repeat_at == index) 0 else index;
        const text = if (same_text) 0 else index;
        item.* = try std.fmt.bufPrint(buffer, "{{\"type\":\"message\",\"id\":\"m{d}\",\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":\"t{d}\"}}]}}", .{ id, text });
        answer = try std.fmt.bufPrint(&answer_buffer, "t{d}", .{text});
    }
    try settleItemsForTesting(storage, tmp, binding, &items, answer);
}

pub const TestingCommits = struct {
    calls: [4]struct { session: protocol.Bounded(protocol.max_session_bytes), admission_id: u64, from_peer: bool } = undefined,
    count: usize = 0,

    pub fn callback(self: *TestingCommits) Store.MessageCommitted {
        return .{ .context = self, .call = record };
    }

    pub fn record(context: *anyopaque, admission: Store.MessageAdmission) void {
        const self: *TestingCommits = @ptrCast(@alignCast(context));
        self.calls[self.count] = .{ .session = .{}, .admission_id = admission.admission_id, .from_peer = admission.from_peer };
        self.calls[self.count].session.set(admission.session) catch unreachable;
        self.count += 1;
    }
};

pub fn denyForTesting(storage: *Store, session: []const u8, key: []const u8, action_id: u64) !void {
    var deny: protocol.PermissionDecisionCommand = .{ .action_id = action_id, .decision = .deny };
    try deny.key.set(key);
    try deny.session.set(session);
    try std.testing.expect(storage.decidePermission(&deny, .{}) == .accepted);
}

pub fn readTestingContent(view: *TestingPage, content: HistoricalContent, out: *std.Io.Writer) !void {
    var reader: TestingReader = undefined;
    try view.openContent(content, &reader);
    defer reader.close();
    var bytes: [256]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const count = try reader.read(offset, &bytes);
        if (count == 0) break;
        try out.writeAll(bytes[0..count]);
        offset += count;
    }
}

pub fn renderTestingEntry(view: *TestingPage, entry: HistoricalEntry, buffer: []u8) ![]const u8 {
    var out = std.Io.Writer.fixed(buffer);
    if (entry.kind == .operation) {
        try out.print("operation.{s}", .{if (entry.effort) |effort| @tagName(effort) else "default"});
        return out.buffered();
    }
    if (entry.kind != .provider_output) {
        try readTestingContent(view, entry.content.?, &out);
        return out.buffered();
    }
    const output = try view.openOutput(entry.position);
    try out.writeAll(@tagName(output.kind));
    if (output.phase != .unphased) try out.print(".{s}", .{@tagName(output.phase)});
    try out.writeByte('{');
    if (output.bag) |bag| try readTestingContent(view, bag, &out);
    try out.writeByte('}');
    if (output.call) |fields| for (fields) |field| {
        try out.writeByte('|');
        try readTestingContent(view, field, &out);
    };
    while (try view.nextOutputPart()) |part| {
        try out.print("|{s}.{s}=", .{ @tagName(part.array), @tagName(part.kind) });
        if (part.text) |text| try readTestingContent(view, text, &out);
        if (part.bag) |bag| {
            try out.writeByte('{');
            try readTestingContent(view, bag, &out);
            try out.writeByte('}');
        }
    }
    return out.buffered();
}

pub fn renderTestingRequest(storage: *Store, binding: AttemptBinding, buffer: []u8) ![]const u8 {
    var view: TestingPage = undefined;
    view.open(storage, binding);
    defer view.close();
    var settings: HistoricalSettings = undefined;
    try view.settings(&settings);
    while (!try view.validateOutputsStep()) {}
    _ = try view.coverage();
    var out = std.Io.Writer.fixed(buffer);
    try readTestingContent(&view, settings.baseline_instructions, &out);
    var cursor: TestingHistoryCursor = .{};
    var entry_buffer: [512]u8 = undefined;
    while (try cursor.next(&view)) |entry| {
        try out.writeByte(';');
        if (entry.kind != .tool_results) {
            try out.writeAll(try renderTestingEntry(&view, entry, &entry_buffer));
            continue;
        }
        try out.writeAll("results[");
        var first = true;
        while (try view.nextToolResult()) |result| {
            if (!first) try out.writeByte(',');
            first = false;
            try readTestingContent(&view, result.call_id, &out);
            try out.writeByte('=');
            if (result.output) |output| try readTestingContent(&view, output, &out);
        }
        try out.writeByte(']');
    }
    return out.buffered();
}

pub const TestingHistoryCursor = struct {
    position: u64 = 0,

    pub fn next(self: *@This(), view: *TestingPage) !?HistoricalEntry {
        const entry = try nextTestingItem(view, self.position);
        if (entry) |item| self.position = item.position;
        return entry;
    }
};

pub fn nextTestingItem(view: *TestingPage, after: u64) !?HistoricalEntry {
    var position = after;
    while (try view.nextEntry(position)) |entry| {
        if (entry.kind != .operation) return entry;
        position = entry.position;
    }
    return null;
}

pub fn openCheckedView(storage: *Store, binding: AttemptBinding, view: *TestingPage) !void {
    view.open(storage, binding);
    var settings: HistoricalSettings = undefined;
    view.settings(&settings) catch |err| {
        view.close();
        return err;
    };
}

pub const ViewRounds = struct {
    store: *Store,
    rounds: u16,
    content_rounds: u16,

    pub fn start(store: *Store) ViewRounds {
        return .{ .store = store, .rounds = store.testing_content_work.rounds, .content_rounds = store.testing_content_work.content_rounds };
    }

    pub fn taken(self: ViewRounds) struct { rounds: u16, content_rounds: u16 } {
        return .{ .rounds = self.store.testing_content_work.rounds - self.rounds, .content_rounds = self.store.testing_content_work.content_rounds - self.content_rounds };
    }
};

pub fn namedStatementForTesting(comptime named: anytype, comptime failed: ?anyerror, comptime fragment: []const u8) [:0]const u8 {
    @setEvalBranchQuota(200_000);
    comptime var found: ?[:0]const u8 = null;
    inline for (named) |pair| {
        if (comptime (failed == null or pair[1] == failed.?) and std.mem.indexOf(u8, pair[0].sql, fragment) != null) {
            if (found != null and !std.mem.eql(u8, found.?, pair[0].sql)) @compileError("two statements hold " ++ fragment);
            found = pair[0].sql;
        }
    }
    return found orelse @compileError("no statement holds " ++ fragment);
}

pub const TestingWorkShape = enum {
    idle,
    finished,
    stopped,
    awaiting,
    running,

    pub fn make(shape: TestingWorkShape, storage: *Store, tmp: *std.testing.TmpDir, comptime name: []const u8) !protocol.Bounded(protocol.max_session_bytes) {
        const answer = [_]TestingAnswerPart{.{ .encoded = "done", .decoded = "done" }};
        switch (shape) {
            .idle => return configureTestSession(storage, name),
            .finished, .stopped => {
                const session = try configureTestSession(storage, name);
                try answerTestTurn(storage, tmp, session.slice(), name ++ "-answer", &answer);
                if (shape == .stopped) {
                    try submitTestMessage(storage, tmp, name ++ "-queued-file", name ++ "-queued", session.slice(), "excluded");
                    var stop = try completeSessionStop(name ++ "-stop", session.slice());
                    try std.testing.expect(storage.stopSession(&stop, .{}) == .accepted);
                }
                return session;
            },
            .awaiting => {
                const session = try configureTestSessionAsk(storage, name);
                try submitTestMessage(storage, tmp, name ++ "-message-file", name ++ "-message", session.slice(), "call");
                const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
                const call = [_]TestingCall{.{ .item_id = name ++ "-item", .name = "bash", .encoded_call_id = name ++ "-call", .decoded_call_id = name ++ "-call", .encoded_arguments = "{\\\"description\\\":\\\"Run no-op command\\\",\\\"cmd\\\":\\\"true\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Run no-op command\",\"cmd\":\"true\",\"timeout_ms\":null}" }};
                try settleCallsForTesting(storage, tmp, binding, name ++ "-metadata", &call);
                return session;
            },
            .running => {
                const session = try TestingWorkShape.awaiting.make(storage, tmp, name);
                const first = try store_testing.queryU64(storage, "SELECT min(action_id) FROM action_operation", .{});
                var allow: protocol.PermissionDecisionCommand = .{ .action_id = first, .decision = .allow_once };
                try allow.key.set(name ++ "-allow");
                try allow.session.set(session.slice());
                try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
                _ = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?;
                return session;
            },
        }
    }
};

pub fn costCycleForTesting(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, index: usize) !void {
    var name: [64]u8 = undefined;
    var key: [64]u8 = undefined;
    try submitTestMessage(storage, tmp, try std.fmt.bufPrint(&name, "cycle-{d}-input", .{index}), try std.fmt.bufPrint(&key, "cycle-{d}-key", .{index}), session, "list the files, then summarize");
    const binding = (try storage.admitModelAttempt(.message, .{})).?.permit.binding;
    const calls = [_]TestingCall{
        .{ .item_id = "item-a", .name = "bash", .encoded_call_id = "call-a", .decoded_call_id = "call-a", .encoded_arguments = "{\\\"description\\\":\\\"List files\\\",\\\"cmd\\\":\\\"ls -la\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"List files\",\"cmd\":\"ls -la\",\"timeout_ms\":null}" },
        .{ .item_id = "item-b", .name = "bash", .encoded_call_id = "call-b", .decoded_call_id = "call-b", .encoded_arguments = "{\\\"description\\\":\\\"Remove files\\\",\\\"cmd\\\":\\\"rm -rf x\\\",\\\"timeout_ms\\\":null}", .decoded_arguments = "{\"description\":\"Remove files\",\"cmd\":\"rm -rf x\",\"timeout_ms\":null}" },
        .{ .item_id = "item-c", .name = "unknown", .encoded_call_id = "call-c", .decoded_call_id = "call-c", .encoded_arguments = "{}", .decoded_arguments = "{}" },
    };
    try settleCallsForTesting(storage, tmp, binding, try std.fmt.bufPrint(&name, "cycle-{d}-calls", .{index}), &calls);
    const first_action = try store_testing.queryU64(storage, "SELECT max(action_id)-1 FROM action_operation", .{});
    var allow: protocol.PermissionDecisionCommand = .{ .action_id = first_action, .decision = .allow_once };
    try allow.key.set(try std.fmt.bufPrint(&key, "cycle-{d}-allow", .{index}));
    try allow.session.set(session);
    try std.testing.expect(storage.decidePermission(&allow, .{}) == .accepted);
    try denyForTesting(storage, session, try std.fmt.bufPrint(&key, "cycle-{d}-deny", .{index}), first_action + 1);
    const action = (try storage.admitNextActionAttempt(.{ .free_credit = .one, .mcp_open = true }, 300_000, .{})).?.permit.binding;
    _ = try storage.settleActionAttempt(action, .succeeded, "total 8\ndrwxr-xr-x 2 user user 4096 a\n-rw-r--r-- 1 user user 120 b\n", .{});
    const continued = (try storage.admitModelAttempt(.tool_continuation, .{})).?.permit.binding;
    const items = [_][]const u8{"{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Two files; the removal was denied.\"}]}"};
    try settleItemsForTesting(storage, tmp, continued, &items, "Two files; the removal was denied.");
}

pub fn testingFullHistory(storage: *Store, tmp: *std.testing.TmpDir, session: []const u8, rounds: ?*u32) ![]u8 {
    var root: [protocol.max_store_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &root);
    var used = std.atomic.Value(u64).init(0);
    var capture: report_domain.SessionReportCapture = .{ .io = std.testing.io, .writer = null, .budget = .{ .used = &used, .limit = 8 * 1024 * 1024 } };
    try capture.create(root[0..length], 1, false);
    defer capture.deinit();
    {
        const entry = try store_core.enter(storage, .none);
        defer entry.release();
        var a: reads_domain.EdgeReadAccess = .open(&entry);
        defer a.deinit();
        try capture.append("{\"head\":0");
        var reply: TestingReportReply = .{ .capture = &capture, .execution = .{ .dispatch_fenced = false, .custody_occupied = 0, .scratch_used_bytes = 0 } };
        var watched: session_report_read_domain.Watched(*TestingReportReply) = .{ .visitor = &reply };
        const before = storage.testing_content_work.rounds;
        try report_domain.readFull(&a, session, &watched);
        try capture.append("}");
        if (rounds) |out| out.* = storage.testing_content_work.rounds - before;
    }
    var report = try capture.seal();
    defer report.deinit();
    const bytes = try std.testing.allocator.alloc(u8, @intCast(report.length));
    errdefer std.testing.allocator.free(bytes);
    var offset: usize = 0;
    while (offset < bytes.len) offset += try report.read(offset, bytes[offset..@min(bytes.len, offset + SessionReport.read_window_bytes)]);
    return bytes;
}

pub const TestingAttempt = struct {
    binding: AttemptBinding,
    content: ContentReference,
    pub const seal: historical_domain.PrefixSeal = .{ .anchor = null, .admission_position = 1, .span_length = 0, .digest = @splat(0), .binding = @splat(0) };

    pub fn admit(storage: *Store, tmp: *std.testing.TmpDir) !TestingAttempt {
        const session = try configureTestSession(storage, "attempt-config");
        try submitTestMessage(storage, tmp, "attempt-input", "attempt-message", session.slice(), "work");
        return .{
            .binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding,
            .content = (try store_testing.observeCommandForTesting(storage, "attempt-message")).kind.message.?.content.value.text,
        };
    }

    pub fn handoff(_: void) !void {}
};

pub const EntryPoint = enum {
    saveHostToolSet,
    saveModelFacts,
    readModelCatalogSource,
    readModelCatalog,
    modelConnectionChoice,
    modelFact,
    readOpenAiModelIds,
    readHostToolSetSet,
    readToolSetHead,
    readHostToolSetRecords,
    readToolPrefixes,
    readHostToolSetText,
    commandExists,
    messagePreflight,
    readSkills,
    readAgentsMd,
    readAgentsMdLatest,
    settleSkillTool,
    configure,
    submitMessageWithModel,
    stopSession,
    archiveSession,
    pinSession,
    retrySession,
    interruptModel,
    permissionTarget,
    decidePermission,
    declineForMessage,
    observeCommand,
    commandResult,
    inspectSession,
    activityPage,
    readDiagnostics,
    catchUpCorpus,
    searchSessions,
    searchActivity,
    openActivityBody,
    activityTool,
    failedResponseBinding,
    readSessionReport,
    readSessionList,
    readArchivedWindow,
    readChangedSessionList,
    publishRetryCrossings,
    actionContent,
    readAction,
    backgroundAction,
    publishActionValue,
    stopAction,
    admitModels,
    advancePartsPressure,
    admitBash,
    readLocalExecutionInput,
    admitActionAttempt,
    readMcpExecutionInput,
    revokeActionSender,
    nextCoreWork,
    nextDelivery,
    nextAction,
    resolveAction,
    targetBirth,
    sendAgentMessage,
    nextDeliveryOnPair,
    receiveAgentMessage,
    readMessageReceipt,
    completeMessage,
    receiveEnding,
    handActionToServer,
    readServerTasks,
    beginHistoryImport,
    appendImportedMessage,
    saveImportedToolSet,
    deriveHeads,
    retireOne,
    openImportedOperation,
    openImportedHead,
    resolveImportedCall,
    sealHistoryImport,
    claimAppCall,
    cutOffAppCall,
    expireAppCall,
    heldAppCall,
    nextAppCallDue,
    nextLegacyApproval,
    finishLegacyApproval,
    approvalOrigin,
    receiveApproval,
    startAgent,
    findTools,
    deliverCreate,
    resumeCreate,
    recoverCreates,
    prepareClient,
    publishClient,
    publishMessage,
    discoverCreate,
    prepareCreate,
    prepareAbortCreate,
    receiveCreate,
    abortCreate,
    stopBlocked,
    receiveStop,
    readReceipt,
    recordReceipt,
    recordGoneStop,
    readCreateReceipt,
    recordCreateReceipt,
    recordAgentCreation,
    verifyCreate,
    resolveCoreCall,
    actionSupersededByStop,
    withActionDispatchHandoff,
    messageAfterActionLaunch,
    settleActionAttempt,
    recoverOneUncertainAction,
    admitRetries,
    dispatchWork,
    operationSupersededByControl,
    supersededSince,
    withDispatchHandoff,
    claimModelAuthRefresh,
    settleModelAttemptFailurePrepared,
    advanceHistoryFloor,
    recoverOneExhaustedModelAttempt,
    settleModelSuccess,
    settleModelSuccessForBash,
    openContentIdentity,
    readOwnedContent,
    readHistoricalSettings,
    readHistoricalEntry,
    validateHistoricalOutputsStep,
    readPrefixSeal,
    recordPrefixSeal,
    readHistoricalParts,
    readHistoricalMessagePart,
    readPublicParts,
    openPublicPart,
    readHistoricalToolResult,
    readTools,
    readProviderTool,
    checkAttempt,
};

pub const round_budgets: std.EnumArray(EntryPoint, u32) = .init(.{
    .commandExists = 1,
    .messagePreflight = 1,
    .readSkills = 2,
    .readAgentsMd = 1,
    .readAgentsMdLatest = 1,
    .settleSkillTool = 3,
    .configure = 4,
    .submitMessageWithModel = 2,
    .stopSession = 2,
    .archiveSession = 2,
    .pinSession = 3,
    .retrySession = 3,
    .interruptModel = 2,
    .permissionTarget = 1,
    .decidePermission = 3,
    .declineForMessage = 3,
    .observeCommand = 3,
    .commandResult = 1,
    .inspectSession = 3,
    .activityPage = 8,
    .readDiagnostics = 2,
    .catchUpCorpus = 3,
    .searchSessions = 3,
    .searchActivity = 5,
    .openActivityBody = 4,
    .activityTool = 4,
    .failedResponseBinding = 1,
    .readSessionReport = 6,
    .readSessionList = 2,
    .readArchivedWindow = 1,
    .readChangedSessionList = 2,
    .publishRetryCrossings = 1,
    .actionContent = 2,
    .readAction = 1,
    .backgroundAction = 2,
    .publishActionValue = 3,
    .stopAction = 3,
    .admitModels = 3,
    .advancePartsPressure = 1,
    .admitBash = 2,
    .readLocalExecutionInput = 2,
    .admitActionAttempt = 2,
    .readMcpExecutionInput = 3,
    .revokeActionSender = 2,
    .nextCoreWork = 1,
    .nextDelivery = 1,
    .nextAction = 1,
    .resolveAction = 2,
    .targetBirth = 1,
    .sendAgentMessage = 3,
    .nextDeliveryOnPair = 2,
    .receiveAgentMessage = 2,
    .readMessageReceipt = 1,
    .completeMessage = 3,
    .receiveEnding = 2,
    .handActionToServer = 2,
    .readServerTasks = 1,
    .beginHistoryImport = 2,
    .appendImportedMessage = 2,
    .saveImportedToolSet = 1,
    .deriveHeads = 1,
    .retireOne = 1,
    .openImportedOperation = 2,
    .openImportedHead = 2,
    .resolveImportedCall = 2,
    .sealHistoryImport = 2,
    .claimAppCall = 3,
    .cutOffAppCall = 4,
    .expireAppCall = 3,
    .heldAppCall = 1,
    .nextAppCallDue = 1,
    .nextLegacyApproval = 1,
    .finishLegacyApproval = 3,
    .approvalOrigin = 1,
    .receiveApproval = 3,
    .startAgent = 5,
    .findTools = 5,
    .deliverCreate = 12,
    .resumeCreate = 8,
    .recoverCreates = 1,
    .prepareClient = 2,
    .publishClient = 4,
    .publishMessage = 5,
    .discoverCreate = 1,
    .prepareCreate = 4,
    .prepareAbortCreate = 2,
    .receiveCreate = 2,
    .abortCreate = 2,
    .stopBlocked = 1,
    .receiveStop = 3,
    .readReceipt = 2,
    .recordReceipt = 1,
    .recordGoneStop = 2,
    .readCreateReceipt = 2,
    .recordCreateReceipt = 2,
    .recordAgentCreation = 3,
    .verifyCreate = 2,
    .resolveCoreCall = 2,
    .actionSupersededByStop = 1,
    .withActionDispatchHandoff = 1,
    .messageAfterActionLaunch = 1,
    .settleActionAttempt = 2,
    .recoverOneUncertainAction = 1,
    .admitRetries = 1,
    .dispatchWork = 1,
    .operationSupersededByControl = 1,
    .supersededSince = 1,
    .withDispatchHandoff = 1,
    .claimModelAuthRefresh = 2,
    .settleModelAttemptFailurePrepared = 2,
    .advanceHistoryFloor = 1,
    .recoverOneExhaustedModelAttempt = 1,
    .settleModelSuccess = 2,
    .settleModelSuccessForBash = 2,
    .openContentIdentity = 1,
    .readOwnedContent = 0,
    .readHistoricalSettings = 1,
    .readHistoricalEntry = 1,
    .validateHistoricalOutputsStep = 1,
    .readPrefixSeal = 1,
    .recordPrefixSeal = 1,
    .readHistoricalParts = 0,
    .readHistoricalMessagePart = 1,
    .readPublicParts = 1,
    .openPublicPart = 2,
    .readHistoricalToolResult = 0,
    .readTools = 1,
    .readProviderTool = 1,
    .checkAttempt = 1,
    .saveModelFacts = 2,
    .readModelCatalogSource = 1,
    .readModelCatalog = 1,
    .modelConnectionChoice = 1,
    .modelFact = 1,
    .readOpenAiModelIds = 1,
    .saveHostToolSet = 1,
    .readHostToolSetSet = 1,
    .readToolSetHead = 1,
    .readHostToolSetRecords = 1,
    .readToolPrefixes = 1,
    .readHostToolSetText = 0,
});

pub const pass_budgets: std.EnumArray(EntryPoint, ?u16) = .initDefault(@as(?u16, null), .{
    .readSessionList = 2,
    .readArchivedWindow = 1,
    .readChangedSessionList = 2,
});

pub fn keepsPassBudget(point: EntryPoint, shape: RoundMeter.QueryShape) bool {
    const budget = pass_budgets.get(point) orelse return true;
    return shape.access_passes == budget;
}

pub const RoundMeter = struct {
    storage: *Store,
    checked: bool = true,
    rounds_before: u16 = 0,
    content_before: u16 = 0,
    shape_before: QueryShape = .{},
    measured: std.EnumArray(EntryPoint, ?Measured) = .initFill(null),

    pub const Measured = struct { rounds: u16, content_rounds: u16, shape: QueryShape };

    pub const QueryShape = struct {
        queries: u64 = 0,
        access_passes: u64 = 0,
        identity_passes: u64 = 0,
        content_queries: u64 = 0,
        controls: u64 = 0,
        prefix_only: u64 = 0,

        pub fn snapshot(storage: *Store) QueryShape {
            const access_passes = storage.testingAccessPasses().*;
            if (storage.engine == .sqlite) return .{ .access_passes = access_passes };
            const state = storage.engine.mysql.state;
            const shape = state.testing_shape;
            return .{
                .queries = state.connection.queries,
                .access_passes = access_passes,
                .identity_passes = shape.identity_passes,
                .content_queries = shape.content_queries,
                .controls = shape.controls,
                .prefix_only = shape.prefix_only,
            };
        }

        pub fn since(after: QueryShape, before: QueryShape) QueryShape {
            var delta: QueryShape = undefined;
            inline for (@typeInfo(QueryShape).@"struct".field_names) |name|
                @field(delta, name) = @field(after, name) -% @field(before, name);
            return delta;
        }

        pub fn checkForward(after: QueryShape, before: QueryShape) error{CounterWentBack}!void {
            inline for (@typeInfo(QueryShape).@"struct".field_names) |name|
                if (@field(after, name) < @field(before, name)) return error.CounterWentBack;
        }

        pub fn expected(shape: QueryShape) u64 {
            return shape.access_passes + shape.identity_passes + shape.content_queries + shape.controls + shape.prefix_only;
        }
    };

    pub fn start(meter: *RoundMeter) void {
        meter.rounds_before = meter.storage.testing_content_work.rounds;
        meter.content_before = meter.storage.testing_content_work.content_rounds;
        meter.shape_before = QueryShape.snapshot(meter.storage);
    }

    pub fn stop(meter: *RoundMeter, point: EntryPoint) error{ WindowRepeated, CounterWentBack }!void {
        if (meter.measured.get(point) != null) return error.WindowRepeated;
        const shape = QueryShape.snapshot(meter.storage);
        if (meter.checked) {
            if (meter.storage.testing_content_work.rounds < meter.rounds_before) return error.CounterWentBack;
            if (meter.storage.testing_content_work.content_rounds < meter.content_before) return error.CounterWentBack;
            try shape.checkForward(meter.shape_before);
        }
        meter.measured.set(point, .{
            .rounds = meter.storage.testing_content_work.rounds -% meter.rounds_before,
            .content_rounds = meter.storage.testing_content_work.content_rounds -% meter.content_before,
            .shape = shape.since(meter.shape_before),
        });
    }
};

pub fn testingAgentSpec(tools: []const []const u8, permission_mode: []const u8) !wire_request.Configuration {
    var spec: wire_request.Configuration = .{};
    spec.model.state = .value;
    try spec.model.value.set("gpt-6.1-sol");
    spec.reasoning_effort.state = .value;
    try spec.reasoning_effort.value.set("low");
    spec.compaction_trigger.state = .value;
    try spec.compaction_trigger.value.set("100000");
    spec.tools.state = .value;
    spec.tools = try .of(tools);
    spec.permission_mode.state = .value;
    try spec.permission_mode.value.set(permission_mode);
    return spec;
}

pub const TwinRounds = struct {
    store: *Store,
    before: u16,

    pub fn start(store: *Store) TwinRounds {
        return .{ .store = store, .before = store.testing_content_work.rounds };
    }

    pub fn taken(self: TwinRounds) u16 {
        return self.store.testing_content_work.rounds - self.before;
    }
};

pub fn rejectedCallsForTesting(storage: *Store, tmp: *std.testing.TmpDir, count: usize) !protocol.Bounded(protocol.max_session_bytes) {
    const session = try configureTestSession(storage, "one-operation-config");
    try submitTestMessage(storage, tmp, "one-operation-input", "one-operation-key", session.slice(), "many calls");
    const binding = (try storage.admitNextModelAttempt(.{})).?.permit.binding;
    var ids: [256][16]u8 = undefined;
    var calls: [256]TestingCall = undefined;
    for (calls[0..count], ids[0..count], 0..) |*call, *id_buffer, index| {
        const id = try std.fmt.bufPrint(id_buffer, "call-{d}", .{index});
        call.* = .{ .item_id = id, .name = "unknown", .encoded_call_id = id, .decoded_call_id = id, .encoded_arguments = "{}", .decoded_arguments = "{}" };
    }
    try settleCallsForTesting(storage, tmp, binding, "one-operation-calls", calls[0..count]);
    return session;
}

pub const failed_purpose_operations_sql = "INSERT INTO model_call(operation_id,turn_id,session_ref,settings_revision,input_cutoff,admission_position,purpose," ++
    "output_reservation,attempt_ordinal,resolution_code,resolved_at,tool_set_id,context_window) " ++
    "WITH RECURSIVE sequence(value) AS (SELECT 1 UNION ALL SELECT value+1 FROM sequence WHERE value<?1) " ++
    "SELECT 100+value,current.turn_id,current.session_ref,current.settings_revision,current.input_cutoff,100+value,value%2," ++
    "0,1,'failed',1,current.tool_set_id,current.context_window FROM sequence CROSS JOIN model_call current WHERE current.operation_id=?2";

test {
    _ = @import("engine/Mysql.zig");
    _ = @import("engine/mysql_content.zig");
    _ = @import("engine/mysql_prepared.zig");
    _ = @import("mysql_testing.zig");
}

pub fn recoverPairForTesting(storage: *Store, tmp: *std.testing.TmpDir, binding: AttemptBinding, prefix: []const u8) ![2]u64 {
    try settleTwoActionsForTesting(storage, tmp, binding, prefix);
    var ids: [2]u64 = undefined;
    for (&ids, 0..) |*id, ordinal| {
        id.* = try store_testing.queryU64(storage, "SELECT action_id FROM action_operation WHERE parent_operation_id=?1 AND call_ordinal=?2", .{ binding.operation_id, ordinal });
        try std.testing.expect(try storage.admitActionAttempt(.{ .action_id = id.*, .runner = .bash }, 300_000, .{}) != null);
    }
    for (ids) |_| try std.testing.expect(try storage.recoverOneUncertainAction(ActiveOperationFilter.empty()));
    return ids;
}

const runtime_catalog = @import("../model_catalog.zig");

const skills_fixture_domain = @import("domain/skills.zig");

pub fn expectWireMigrationFacts(storage: *Store, tmp: *std.testing.TmpDir) !void {
    _ = try expectOneWork(storage, tmp, "d8mv7p", "working");
    _ = try expectOneWork(storage, tmp, "brhkcj", "pending");
    var row = try testingListRow(storage, tmp, "brhkcj");
    defer row.deinit();
    try std.testing.expectEqualStrings("d8mv7p", row.get(&.{"parent"}).string);
    var child: protocol.Bounded(protocol.max_session_bytes) = .{};
    try child.set("brhkcj");
    const page = try store_core.activityPageForTesting(storage, .{ .session = child, .kinds = .initMany(&.{ .call, .approval_requested }) });
    try std.testing.expectEqual(@as(usize, 4), page.count);
    var calls: usize = 0;
    var approvals: usize = 0;
    for (page.items[0..page.count]) |item| {
        const ordinal = switch (item.value) {
            .call => |call| ordinal: {
                calls += 1;
                try std.testing.expectEqualStrings("bash", call.tool.?.slice());
                try std.testing.expectEqualStrings(if (call.call_ordinal == 0) "Run first command" else "Run second command", call.description.?.slice());
                try std.testing.expect(call.server == null);
                break :ordinal call.call_ordinal;
            },
            .approval_requested => |approval| ordinal: {
                approvals += 1;
                try std.testing.expectEqualStrings("brhkcj", approval.session.slice());
                try std.testing.expectEqualStrings("bash", approval.tool.?.slice());
                try std.testing.expectEqualStrings(if (approval.call_ordinal == 0) "Run first command" else "Run second command", approval.description.?.slice());
                try std.testing.expect(approval.server == null);
                break :ordinal approval.call_ordinal;
            },
            else => return error.UnexpectedActivity,
        };
        try expectActivityArguments(storage, child, item, if (ordinal == 0)
            "{\"description\":\"Run first command\",\"cmd\":\"one\",\"timeout_ms\":null}"
        else
            "{\"description\":\"Run second command\",\"cmd\":\"two\",\"timeout_ms\":null}");
    }
    try std.testing.expectEqual(@as(usize, 2), calls);
    try std.testing.expectEqual(@as(usize, 2), approvals);
}

pub fn expectActivityArguments(storage: *Store, session: protocol.Bounded(protocol.max_session_bytes), item: protocol.ActivityItem, expected: []const u8) !void {
    var reader: ContentReader = undefined;
    reader.open(try storage.openActivityContent(&.{ .session = session, .position = item.position, .ordinal = item.ordinal }));
    defer reader.close();
    var bytes: [1024]u8 = undefined;
    const length = try reader.read(0, &bytes);
    try std.testing.expectEqualStrings(expected, bytes[0..length]);
}

pub const membership_records = store_testing.hostToolRecordsWith(&.{.{ .name = "fetch_page", .owner = .mcp, .server = "docs", .description = "Fetch a page.", .input_schema = "{\"type\":\"object\"}" }});
pub fn membershipToolSet(digests: *[membership_records.len][32]u8) tool_defs.HostToolSet {
    for (&membership_records, digests) |*record, *digest| digest.* = tool_defs.recordDigest(record);
    return .{ .records = &membership_records, .digests = digests };
}

pub const CompareWork = struct {
    staged: report_domain.WorkRead,
    one: report_domain.WorkRead,
    status: anyerror!void,
};

fn readOneWork(a: *reads_domain.ReadAccess, out: *report_domain.WorkRead) !void {
    var rows: report_domain.WorkRows = .{};
    try rows.queue(a, out[0..1]);
    try store_access.runNamed(a, report_domain.work_rows_failures, error.CorruptStore);
    try rows.finish();
}

pub fn compareWorkForTesting(storage: *Store, session: []const u8) !CompareWork {
    const entry = try store_core.enter(storage, .none);
    defer entry.release();
    var a: reads_domain.ReadAccess = .open(&entry);
    defer a.deinit();
    var result: CompareWork = .{ .staged = .{ .session = session }, .one = .{ .session = session }, .status = {} };
    result.status = report_domain.readWorks(&a, (&result.staged)[0..1]);
    const one_status: anyerror!void = readOneWork(&a, &result.one);
    if (result.status) |_| {
        try one_status;
        try std.testing.expectEqualDeep(result.staged.inputs, result.one.inputs);
        try std.testing.expectEqualDeep(result.staged.outcome(), result.one.outcome());
        try std.testing.expectEqual(result.staged.cutoff, result.one.cutoff);
    } else |staged_err| {
        try std.testing.expectError(staged_err, one_status);
    }
    return result;
}
