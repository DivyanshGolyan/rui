const std = @import("std");
const import_output = @import("import_output.zig");
const import_transcript = @import("import_transcript.zig");
const named_scratch = @import("named_scratch.zig");
const output_decode = @import("output_decode.zig");
const output_format = @import("output_format.zig");
const protocol = @import("protocol.zig");
const store_module = @import("store.zig");
const tool_name = @import("tool_name.zig");
const tool_record = @import("tool_record.zig");
const wire_request = @import("wire_request.zig");
const InputCapture = @import("InputCapture.zig");
const ScratchBudget = @import("ScratchBudget.zig");
const createUnfilled = @import("heap_unfilled.zig").createUnfilled;

const Step = store_module.HistoryImport.Step;

const max_distinct_imported_calls = 1024;
const parts_spool_ordinal = 250;
const parts_index_ordinal = 251;

pub const Refusal = enum {
    unsupported_transcript_version,
    invalid_source,
    invalid_tool_name,
    too_many_calls,
    session_unrouted,
    framing_rejected,
    settlement_stale,
    conflict,
};

pub const no_recorded_output = "The source of this imported history recorded no output for this call.";

pub const no_recorded_summary = "The source of this imported history cleared the model's context here and recorded no summary of what came before.";

pub const Begun = struct { import_id: u64, next_ordinal: u64, sealed: bool };
pub const Landed = struct { dropped_reasoning: u64 };
pub const Sealed = struct { sealed: bool, landed: u64 };

pub fn Answer(comptime Facts: type) type {
    return union(enum) {
        answered: Facts,
        refused: []const u8,
    };
}

pub const Importer = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    store: *store_module.Store,
    scratch_path: []const u8,
    budget: ScratchBudget,
    retained_scratch: *?named_scratch.Owner,
    served: *const protocol.Served,
    request_number: u64,
    faults: store_module.Faults = .{},

    pub fn begin(self: *Importer, command: *const @FieldType(wire_request.Request, "history_import_begin"), client: ?*Client, result: Client.Result) !?Answer(Begun) {
        if (command.transcript_version != import_transcript.version) return .{ .refused = @tagName(Refusal.unsupported_transcript_version) };
        const source: store_module.HistoryImport.Source = .{ .system = command.source.system.slice(), .version = command.source.version.slice(), .id = command.source.id.slice() };
        if (!source.valid()) return .{ .refused = @tagName(Refusal.invalid_source) };
        if (client != null and result == .start) {
            try client.?.importWrite(.import_begin, command.session.slice(), .{ .source = source, .transcript_version = command.transcript_version }, self.faults);
            return null;
        }
        const answer = if (client != null) result.import_begin else try self.store.beginHistoryImport(command.session.slice(), source, command.transcript_version, self.faults);
        return switch (answer) {
            .begun => |begun| .{ .answered = .{ .import_id = begun.import_id, .next_ordinal = begun.next_ordinal, .sealed = begun.sealed } },
            .refused => |reason| .{ .refused = @tagName(reason) },
        };
    }

    pub fn seal(self: *Importer, command: *const @FieldType(wire_request.Request, "history_import_seal"), client: ?*Client, result: Client.Result) !?Answer(Sealed) {
        const answer = if (client) |request| switch (result) {
            .start => {
                try request.submitRead(.{ .import_home = command.import_id });
                return null;
            },
            .import_home => |home| if (home) |facts| {
                try request.importWrite(.import_seal, &facts.session.ref, .{ .import_id = command.import_id, .items = command.item_count, .facts = facts }, self.faults);
                return null;
            } else store_module.HistoryImport.SealAnswer.import_not_found,
            .import_seal => |saved| saved,
            else => unreachable,
        } else try self.store.sealHistoryImport(command.import_id, command.item_count, self.faults);
        return switch (answer) {
            .sealed => .{ .answered = .{ .sealed = true, .landed = command.item_count } },
            .count_mismatch => |mismatch| .{ .answered = .{ .sealed = false, .landed = mismatch.landed } },
            .import_not_found, .item_unfinished => .{ .refused = @tagName(std.meta.activeTag(answer)) },
        };
    }

    pub fn landItem(self: *Importer, command: *const @FieldType(wire_request.Request, "history_import_item"), client: ?*Client, pending: *?*ItemFlow, result: Client.Result) !?Answer(Landed) {
        if (pending.*) |flow| return flow.advance(self, client, result);
        if (command.item.length > import_transcript.max_line_bytes) return .{ .refused = @tagName(import_transcript.Refusal.too_large) };
        var memory: std.heap.ArenaAllocator = .init(self.allocator);
        defer memory.deinit();
        const arena = if (client) |request| request.arena() else memory.allocator();
        const line = try arena.alloc(u8, @intCast(command.item.length));
        const file = command.item.file orelse return error.MissingContentCustody;
        if (try file.readPositionalAll(self.io, line, 0) != line.len) return error.UnexpectedEndOfFile;
        const item = switch (try import_transcript.parseItem(arena, command.ordinal, line)) {
            .item => |value| value,
            .refused => |reason| return .{ .refused = @tagName(reason) },
        };
        const flow = try arena.create(ItemFlow);
        flow.* = .{ .arena = arena, .item = item, .session = command.session.slice(), .step = .{ .import_id = command.import_id, .ordinal = command.ordinal } };
        if (client != null) pending.* = flow;
        defer if (client == null) flow.deinit();
        return flow.advance(self, client, result);
    }

    fn routeOf(self: *Importer, observation: *store_module.SessionObservation) Answer(protocol.Codec) {
        if (!observation.found) return .{ .refused = @tagName(store_module.HistoryImport.Refusal.session_not_found) };
        const unrouted: Answer(protocol.Codec) = .{ .refused = @tagName(Refusal.session_unrouted) };
        const provider = observation.provider orelse return unrouted;
        const codec = observation.codec orelse return unrouted;
        const protocols = self.served.protocols(provider.slice());
        if (protocols.formats == null or !protocols.servesSaved(codec)) return unrouted;
        return .{ .answered = codec };
    }

    fn captureParts(self: *Importer, capture: *InputCapture, parts: []const import_transcript.Part) !InputCapture.Loan {
        var spool_buffer: [96]u8 = undefined;
        var index_buffer: [96]u8 = undefined;
        const spool_name = named_scratch.NumericName.request.format(&spool_buffer, self.request_number, parts_spool_ordinal) catch unreachable;
        const index_name = named_scratch.NumericName.request.format(&index_buffer, self.request_number, parts_index_ordinal) catch unreachable;
        const spool = try self.openScratch(spool_name);
        const index = self.openScratch(index_name) catch |err| {
            spool.close(self.io);
            return err;
        };
        capture.init(self.io, spool, index, self.budget);
        errdefer capture.close();
        for (parts) |part| {
            const bytes = switch (part) {
                .text => |text| text,
                .image => |image| image.bytes,
            };
            switch (part) {
                .text => try capture.begin(.text, bytes.len),
                .image => |image| try capture.begin(.{ .image = .{ .assertion = image.format } }, bytes.len),
            }
            var at: usize = 0;
            while (at < bytes.len) {
                var allowance = bytes.len - at;
                at += try capture.append(bytes[at..], &allowance, false);
            }
            switch (part) {
                .text => try capture.end(),
                .image => |image| try capture.endImage(image.format),
            }
        }
        return capture.seal();
    }

    fn prepareFrame(self: *Importer, binding: store_module.AttemptBinding, codec: protocol.Codec, framed: import_output.Framed) !?Frame {
        var response_buffer: [96]u8 = undefined;
        var metadata_buffer: [96]u8 = undefined;
        const response_name = named_scratch.NumericName.response.format(&response_buffer, binding.operation_id, binding.attempt_ordinal) catch unreachable;
        const metadata_name = named_scratch.NumericName.@"response-metadata".format(&metadata_buffer, binding.operation_id, binding.attempt_ordinal) catch unreachable;
        if (!self.budget.allocate(framed.bytes.len)) return error.ScratchCapacityExhausted;
        var keep = false;
        defer self.budget.release(framed.bytes.len);
        const source = try self.openScratch(response_name);
        defer source.close(self.io);
        try source.writeStreamingAll(self.io, framed.bytes);

        var metadata = try output_format.OutputMetadataWriter.init(self.io, self.scratch_path, metadata_name, self.budget, .{}, self.retained_scratch);
        defer if (!keep) metadata.deinit();
        const workspace = try createUnfilled(self.allocator, Workspace);
        defer self.allocator.destroy(workspace);
        try workspace.event_data.init(self.io, self.scratch_path, response_name, self.budget, false, self.retained_scratch);
        defer if (!keep) workspace.event_data.deinit();
        output_decode.interpret(
            &workspace.interpret,
            codec,
            self.io,
            source,
            framed.bytes.len,
            &metadata,
            &workspace.event_data,
            .assistant_response,
            .{},
            &workspace.provider_failure,
            &workspace.interpretation,
        );
        const accepted = switch (workspace.interpretation) {
            .accepted => |*value| value,
            .rejected => return null,
        };
        const validated = &accepted.output;
        const output: store_module.ValidatedOutput = .{
            .source = validated.source,
            .source_length = validated.source_length,
            .metadata = metadata.file,
            .item_count = validated.item_count,
            .call_count = validated.call_count,
            .returned_effort = validated.returned_effort,
            .answer_item_ordinal = validated.answer_item_ordinal,
            .answer_length = validated.answer_length,
            .answer_digest = validated.answer_digest,
            .ending = validated.ending,
            .response_id = validated.evidence.response_id,
            .model_evidence = accepted.model_evidence,
            .request_id = .{},
        };
        keep = true;
        return .{ .output = output, .metadata = metadata, .events = workspace.event_data };
    }

    fn openScratch(self: *Importer, name: []const u8) !std.Io.File {
        var scratch = try std.Io.Dir.cwd().openDir(self.io, self.scratch_path, .{});
        defer scratch.close(self.io);
        const file = try scratch.createFile(self.io, name, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
        scratch.deleteFile(self.io, name) catch |err| {
            self.retained_scratch.* = .init(self.io, file, null, name, null, 0, .native);
            return err;
        };
        return file;
    }
};

const Client = store_module.ClientRequest;

pub const ItemFlow = struct {
    item: import_transcript.Item,
    session: []const u8,
    step: Step,
    arena: std.mem.Allocator,
    observation: *store_module.SessionObservation = undefined,
    codec: protocol.Codec = undefined,
    offered: tool_record.HostToolSet = undefined,
    imported: store_module.ImportedItem = undefined,
    dropped_reasoning: u64 = 0,
    frame: ?Frame = null,
    capture: ?*InputCapture = null,
    next: usize = 0,
    landed: ?Landed = null,

    pub fn deinit(flow: *ItemFlow) void {
        if (flow.frame) |*frame| frame.close();
        if (flow.capture) |capture| capture.close();
    }

    fn captureImages(flow: *ItemFlow, doors: *Importer, parts: []const import_transcript.Part) !?InputCapture.Loan {
        if (!imaged(parts)) return null;
        const capture = try flow.arena.create(InputCapture);
        const loan = try doors.captureParts(capture, parts);
        flow.capture = capture;
        return loan;
    }

    fn calls(flow: *const ItemFlow) []const import_transcript.Reply {
        return if (flow.item == .assistant) flow.item.assistant.replies else &.{};
    }

    fn route(flow: *ItemFlow, doors: *Importer) !?Answer(Landed) {
        switch (doors.routeOf(flow.observation)) {
            .answered => |codec| flow.codec = codec,
            .refused => |reason| return .{ .refused = reason },
        }
        const offered = switch (try importedToolSet(flow.arena, flow.calls())) {
            .set => |set| set,
            .refused => |reason| return .{ .refused = @tagName(reason) },
        };
        flow.offered = offered;
        return null;
    }

    fn prepareFrame(flow: *ItemFlow, doors: *Importer, binding: store_module.AttemptBinding) !bool {
        const model = flow.observation.model.slice();
        const framed = switch (flow.item) {
            .assistant => |*assistant| try import_output.frame(flow.arena, flow.codec, model, assistant),
            .head => |head| try import_output.frameSummary(flow.arena, flow.codec, model, head.summary orelse no_recorded_summary),
            else => unreachable,
        };
        flow.imported = .{ .session = flow.session, .step = flow.step };
        flow.dropped_reasoning = framed.dropped_reasoning;
        flow.frame = try doors.prepareFrame(binding, flow.codec, framed);
        return flow.frame != null;
    }

    fn start(flow: *ItemFlow, doors: *Importer, client: ?*Client) !?Client.Result {
        var key_buffer: [Step.max_key_bytes]u8 = undefined;
        const key = flow.step.key(&key_buffer);
        switch (flow.item) {
            .user => |parts| {
                const command = try flow.arena.create(wire_request.MessageCommand);
                command.* = .{};
                const loan = try flow.captureImages(doors, parts);
                if (loan == null) {
                    const text = try joinedText(flow.arena, parts);
                    command.text = .{ .state = .value, .borrowed = text.ptr, .length = text.len, .digest = protocol.contentDigest(text) };
                }
                command.session.set(flow.session) catch return error.InvalidSession;
                command.key.set(key) catch unreachable;
                if (client) |request| {
                    try request.write(.message, command, .{ .initial = null, .captured = null, .committed = null, .receipt = null, .parts = loan, .import_step = &flow.step }, doors.faults);
                    return null;
                }
                return .{ .message = try doors.store.appendImportedMessage(command, loan, flow.step, doors.faults) };
            },
            .instructions => |text| {
                const command = try flow.arena.create(wire_request.ConfigureCommand);
                command.* = .{};
                command.session.set(flow.session) catch return error.InvalidSession;
                command.key.set(key) catch unreachable;
                command.configuration.instructions = .{ .state = .value, .borrowed = text.ptr, .length = text.len, .digest = protocol.contentDigest(text) };
                if (client) |request| {
                    try request.write(.configure, command, .{ .preset = null, .initial = null, .reload = null, .committed = null, .receipt = null, .import_step = &flow.step }, doors.faults);
                    return null;
                }
                return .{ .configure = try doors.store.configureImported(command, flow.step, doors.faults) };
            },
            .assistant, .head => {
                flow.observation = try flow.arena.create(store_module.SessionObservation);
                if (client) |request| {
                    try request.submitRead(.{ .import_route = .{ .session = flow.session, .out = flow.observation } });
                    return null;
                }
                try doors.store.inspectSession(flow.session, flow.observation);
                return .import_route;
            },
        }
    }

    fn advance(flow: *ItemFlow, doors: *Importer, client: ?*Client, initial: Client.Result) !?Answer(Landed) {
        var result = initial;
        const session = flow.session;
        while (true) {
            switch (result) {
                .start => {
                    result = try flow.start(doors, client) orelse return null;
                    continue;
                },
                inline .message, .configure => |answer| return switch (answer) {
                    .accepted => .{ .answered = .{ .dropped_reasoning = 0 } },
                    .rejected => |rejected| .{ .refused = @tagName(rejected.code) },
                    .conflict => .{ .refused = @tagName(Refusal.conflict) },
                    .session_damaged => error.SessionDamaged,
                    .infrastructure_failure => error.CanonicalStoreFailure,
                },
                .import_route => {
                    if (try flow.route(doors)) |answer| return answer;
                    if (client) |request| {
                        try request.importWrite(.import_tools, "", &flow.offered, .{});
                        return null;
                    }
                    result = .{ .import_tools = try store_module.opening.saveImportedToolSet(doors.store, &flow.offered) };
                    continue;
                },
                .import_tools => |id| {
                    const first: ?u64 = if (flow.item == .head) flow.item.head.first_kept else null;
                    if (client) |request| {
                        try request.importWrite(.import_open, session, .{ .step = &flow.step, .tool_set_id = id, .first_kept = first }, doors.faults);
                        return null;
                    }
                    result = .{ .import_open = if (first) |kept| try doors.store.openImportedHead(session, flow.step, id, kept, doors.faults) else try doors.store.openImportedOperation(session, flow.step, id, doors.faults) };
                    continue;
                },
                .import_open => |opened| switch (opened) {
                    .refused => |reason| if (flow.item == .head or reason != .nothing_to_answer) return .{ .refused = @tagName(reason) },
                    .opened => |binding| {
                        if (!try flow.prepareFrame(doors, binding)) return .{ .refused = @tagName(Refusal.framing_rejected) };
                        const output = &flow.frame.?.output;
                        if (client) |request| {
                            try request.importWrite(.import_settle, session, .{ .binding = binding, .output = output, .imported = &flow.imported }, doors.faults);
                            return null;
                        }
                        try doors.store.settleImportedOperation(binding, output, flow.imported, doors.faults);
                        result = .{ .import_settle = null };
                        continue;
                    },
                },
                .import_settle => {
                    flow.frame.?.close();
                    flow.frame = null;
                    flow.landed = .{ .dropped_reasoning = flow.dropped_reasoning };
                },
                .import_resolve => |answer| {
                    if (flow.capture) |capture| capture.close();
                    flow.capture = null;
                    switch (answer) {
                        .resolved => if (flow.landed == null) {
                            flow.landed = .{ .dropped_reasoning = 0 };
                        },
                        .refused => |reason| if (reason != .unknown_call) return .{ .refused = @tagName(reason) },
                    }
                },
                else => unreachable,
            }
            const replies = flow.calls();
            while (flow.next < replies.len) {
                const reply = &replies[flow.next];
                flow.next += 1;
                if (reply.* != .call) continue;
                const call = &reply.call;
                const recorded = try recordedResult(flow.arena, call, try flow.captureImages(doors, call.parts));
                if (client) |request| {
                    try request.importWrite(.import_resolve, session, .{ .step = &flow.step, .call_id = call.call_id, .recorded = recorded }, doors.faults);
                    return null;
                }
                result = .{ .import_resolve = try doors.store.resolveImportedCall(session, flow.step, call.call_id, recorded, doors.faults) };
                break;
            } else return if (flow.landed) |landed| .{ .answered = landed } else .{ .refused = @tagName(store_module.ImportOpen.Refusal.nothing_to_answer) };
        }
    }
};

const Frame = struct {
    output: store_module.ValidatedOutput,
    metadata: output_format.OutputMetadataWriter,
    events: output_decode.EventData,

    fn close(frame: *Frame) void {
        frame.events.deinit();
        frame.metadata.deinit();
    }
};

const Workspace = struct {
    interpret: output_decode.Interpret,
    event_data: output_decode.EventData,
    provider_failure: output_decode.ProviderFailure,
    interpretation: output_decode.Interpretation,
};

pub const ToolSet = union(enum) {
    set: tool_record.HostToolSet,
    refused: Refusal,
};

pub fn importedToolSet(arena: std.mem.Allocator, replies: []const import_transcript.Reply) error{OutOfMemory}!ToolSet {
    var calls: usize = 0;
    for (replies) |reply| calls += @intFromBool(reply == .call);
    const names = try arena.alloc([]const u8, calls);
    var at: usize = 0;
    for (replies) |reply| if (reply == .call) {
        if (!tool_name.valid(reply.call.name)) return .{ .refused = .invalid_tool_name };
        names[at] = reply.call.name;
        at += 1;
    };
    std.mem.sortUnstable([]const u8, names, {}, lessThanName);
    var distinct: usize = 0;
    for (names, 0..) |name, index| {
        if (index != 0 and std.mem.eql(u8, names[index - 1], name)) continue;
        names[distinct] = name;
        distinct += 1;
    }
    if (distinct > max_distinct_imported_calls) return .{ .refused = .too_many_calls };
    const records = try arena.alloc(tool_record.Record, distinct);
    const digests = try arena.alloc([32]u8, distinct);
    for (names[0..distinct], records, digests) |name, *record, *digest| {
        record.* = .{ .name = name, .owner = .imported };
        digest.* = tool_record.recordDigest(record);
    }
    return .{ .set = .{ .records = records, .digests = digests } };
}

fn lessThanName(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

pub fn recordedResult(arena: std.mem.Allocator, call: *const import_transcript.Call, captured: ?InputCapture.Loan) error{OutOfMemory}!store_module.Store.ImportedResult {
    if (call.outcome == .lost) return .lost;
    const value: store_module.Store.ActionValue = if (captured) |loan| .{ .parts = loan } else value: {
        const joined = try joinedText(arena, call.parts);
        break :value .{ .text = if (joined.len == 0) no_recorded_output else joined };
    };
    return switch (call.outcome) {
        .succeeded => .{ .succeeded = value },
        .failed => .{ .failed = value },
        .lost => unreachable,
    };
}

fn imaged(parts: []const import_transcript.Part) bool {
    for (parts) |part| if (part == .image) return true;
    return false;
}

fn joinedText(arena: std.mem.Allocator, parts: []const import_transcript.Part) error{OutOfMemory}![]const u8 {
    var total: usize = 0;
    for (parts, 0..) |part, index| total += part.text.len + @intFromBool(index != 0);
    const joined = try arena.alloc(u8, total);
    var at: usize = 0;
    for (parts, 0..) |part, index| {
        if (index != 0) {
            joined[at] = '\n';
            at += 1;
        }
        @memcpy(joined[at..][0..part.text.len], part.text);
        at += part.text.len;
    }
    return joined;
}

fn testCall(call_id: []const u8, name: []const u8, outcome: import_transcript.Outcome, parts: []const import_transcript.Part) import_transcript.Reply {
    return .{ .call = .{ .call_id = call_id, .name = name, .arguments = "{}", .outcome = outcome, .parts = parts } };
}

test "an item's imported tool set holds each distinct call name once, in name order" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const replies = [_]import_transcript.Reply{
        .{ .text = "reading" },
        testCall("c1", "read_file", .succeeded, &.{}),
        testCall("c2", "bash", .failed, &.{}),
        testCall("c3", "read_file", .lost, &.{}),
    };
    const offered = (try importedToolSet(arena, &replies)).set;
    try std.testing.expectEqual(@as(usize, 2), offered.records.len);
    try std.testing.expectEqualStrings("bash", offered.records[0].name);
    try std.testing.expectEqualStrings("read_file", offered.records[1].name);
    for (offered.records, offered.digests) |*record, digest| {
        try std.testing.expectEqual(tool_record.Owner.imported, record.owner);
        try std.testing.expectEqualSlices(u8, &tool_record.recordDigest(record), &digest);
    }
    try std.testing.expect(offered.valid());

    const answer = (try importedToolSet(arena, &.{.{ .text = "done" }})).set;
    try std.testing.expectEqual(@as(usize, 0), answer.records.len);
    try std.testing.expect(answer.valid());
}

test "a call naming something that is no tool name is refused by that rule" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const named = [_]import_transcript.Reply{testCall("c1", "read.file", .succeeded, &.{})};
    try std.testing.expectEqual(Refusal.invalid_tool_name, (try importedToolSet(arena_state.allocator(), &named)).refused);
}

test "an imported result carries the text the source recorded, and never an empty one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const two = [_]import_transcript.Part{ .{ .text = "first" }, .{ .text = "second" } };
    const succeeded = testCall("c1", "read_file", .succeeded, &two);
    const joined = try recordedResult(arena, &succeeded.call, null);
    try std.testing.expectEqualStrings("first\nsecond", joined.succeeded.text);

    const failed = testCall("c2", "read_file", .failed, &.{.{ .text = "no such file" }});
    try std.testing.expectEqualStrings("no such file", (try recordedResult(arena, &failed.call, null)).failed.text);

    const silent = testCall("c3", "read_file", .succeeded, &.{});
    try std.testing.expectEqualStrings(no_recorded_output, (try recordedResult(arena, &silent.call, null)).succeeded.text);

    const lost = testCall("c4", "read_file", .lost, &.{});
    try std.testing.expectEqual(import_transcript.Outcome.lost, std.meta.activeTag(try recordedResult(arena, &lost.call, null)));
}

test "a part list holding an image takes the capture route, and only that list" {
    const image: import_transcript.Part = .{ .image = .{ .format = .png, .bytes = "" } };
    try std.testing.expect(imaged(&.{image}));
    try std.testing.expect(imaged(&.{ .{ .text = "look" }, image }));
    try std.testing.expect(!imaged(&.{.{ .text = "look" }}));
    try std.testing.expect(!imaged(&.{}));
}

test "an imported part list is captured as the ordered input a live one is, and charges nothing after it closes" {
    const png = @import("input_media.zig").png_fixture;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [4096]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root);
    var used: std.atomic.Value(u64) = .init(0);
    var retained: ?named_scratch.Owner = null;
    var importer: Importer = .{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .store = undefined,
        .scratch_path = root[0..root_length],
        .budget = .{ .used = &used, .limit = 1 << 20 },
        .retained_scratch = &retained,
        .served = undefined,
        .request_number = 7,
    };
    const parts = [_]import_transcript.Part{ .{ .text = "look" }, .{ .image = .{ .format = .png, .bytes = png } } };

    var capture: InputCapture = undefined;
    const loan = try importer.captureParts(&capture, &parts);
    defer capture.close();
    try std.testing.expectEqual(@as(u32, 2), loan.count);
    try std.testing.expectEqual(@as(?InputCapture.Loan.TextIdentity, null), loan.single_text);

    var cursor = loan.cursor();
    const text = (try cursor.next()).?;
    try std.testing.expect(text.kind == .text);
    try std.testing.expectEqual(@as(u64, "look".len), text.range.length);
    try std.testing.expectEqual(@import("content_string.zig").digest("look"), text.range.digest);
    const pictured = (try cursor.next()).?;
    try std.testing.expectEqual(@import("input_media.zig").Metadata{ .format = .png, .width = 1, .height = 1 }, pictured.kind.image.media);
    try std.testing.expectEqual(@as(?@import("input_parts.zig").Name, null), pictured.kind.image.name);
    try std.testing.expectEqual(@as(u64, png.len), pictured.range.length);
    try std.testing.expectEqual(@import("content_string.zig").digest(png), pictured.range.digest);
    try std.testing.expect((try cursor.next()) == null);
    try std.testing.expect(used.load(.acquire) != 0);

    capture.close();
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    try std.testing.expect(retained == null);
}

test "history import keeps reasoning only in the saved Session dialect on both Persistent routes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [protocol.max_store_bytes]u8 = undefined;
    const scratch = root[0..try tmp.dir.realPath(io, &root)];
    var served: protocol.Served = .{};
    try served.put(protocol.servedEntry(.codex, .chatgpt_device));
    try served.put(protocol.servedEntry(.chatgpt, .chatgpt_plan));
    var storage: store_module.Store = undefined;
    try store_module.testingStoreWith(&.{ .engine = .sqlite }, &storage, &tmp, io, .{ .served = served });
    defer storage.close() catch unreachable;
    var used: std.atomic.Value(u64) = .init(0);
    var retained: ?named_scratch.Owner = null;
    var importer: Importer = .{
        .io = io,
        .allocator = std.testing.allocator,
        .store = &storage,
        .scratch_path = scratch,
        .budget = .{ .used = &used, .limit = 1 << 24 },
        .retained_scratch = &retained,
        .served = &served,
        .request_number = 1,
    };
    const Offline = struct {
        fn land(doors: *Importer, arena: std.mem.Allocator, session: []const u8, step: Step, item: import_transcript.Item) !Answer(Landed) {
            var flow: ItemFlow = .{ .arena = arena, .session = session, .step = step, .item = item };
            defer flow.deinit();
            return (try flow.advance(doors, null, .start)).?;
        }
    };
    const model = "gpt-6.3-astra";
    const reasoning = "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"opaque\"}";
    for (served.items()) |entry| {
        for ([_][]const u8{ "persistent", "high" }) |effort| {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            const key = try std.fmt.allocPrint(alloc, "{s}-{s}", .{ entry.name.slice(), effort });
            var create = try store_module.testingCompleteConfiguration(key, "", scratch, model);
            try create.configuration.provider.value.set(entry.name.slice());
            create.configuration.reasoning_effort.state = .value;
            try create.configuration.reasoning_effort.value.set(effort);
            create.configuration.tools = try .of(&.{});
            const created = try storage.configure(&create, .{});
            try std.testing.expect(created == .accepted);
            const session = created.accepted.session.slice();
            const begun = try storage.beginHistoryImport(session, .{ .system = "test", .version = "1", .id = key }, import_transcript.version, .{});
            var step: Step = .{ .import_id = begun.begun.import_id, .ordinal = 0 };
            for ([_][]const u8{ "client_clock", "openai_responses" }) |dialect| {
                try std.testing.expect(try Offline.land(&importer, alloc, session, step, .{ .user = &.{.{ .text = "question" }} }) == .answered);
                step.ordinal += 1;
                const answer = try Offline.land(&importer, alloc, session, step, .{ .assistant = .{
                    .model = model,
                    .dialect = dialect,
                    .replies = &.{ .{ .reasoning = reasoning }, .{ .text = "answer" } },
                } });
                try std.testing.expect(answer == .answered);
                const matches = std.mem.eql(u8, effort, "persistent") == std.mem.eql(u8, dialect, "client_clock");
                try std.testing.expectEqual(@as(u64, @intFromBool(!matches)), answer.answered.dropped_reasoning);
                step.ordinal += 1;
            }
            try std.testing.expect(try Offline.land(&importer, alloc, session, step, .{ .head = .{ .first_kept = 2, .summary = "first exchange" } }) == .answered);
            try std.testing.expect(try storage.sealHistoryImport(step.import_id, step.ordinal + 1, .{}) == .sealed);
        }
    }
}
