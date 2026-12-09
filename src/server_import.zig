//! The Host's doors for history import (#2081): one foreign conversation becomes a Session's
//! history, one `transcript/1` item per request. `Importer.begin` binds a fresh Session to the
//! source, `Importer.landItem` lands one item, and `Importer.seal` ends the import.
//!
//! Lowering one item onto the Store's import calls is this file's whole job. A user item is the
//! Session's next Message. An instructions item is the Session's next instructions revision, so the
//! last one landed is the system prompt it holds. An assistant item lands over several commits, all
//! at its step: its distinct call names become an imported tool set, that set opens its Operation,
//! the Host frames the item as the response stream its Session's codec would have received and
//! settles it through the live decoder, then each call's recorded result resolves that call in
//! order. A head item is one imported compaction: its Operation opens floored below the item it
//! keeps from, and its summary is framed and settled the same way, so the next request starts at
//! that summary as it would after a compaction Rui ran itself.
//!
//! Every refusal answers under the name of the rule that refused it: the hub's own reasons
//! (`import_transcript.Refusal`), the Store's (`history_import`, `import_open`, `import_result`,
//! `protocol.MessageRejection`), or `Refusal` below for what this importer does not land yet.
//! A fault of the capture an item's parts take is none of these: it refuses the request itself,
//! under the name the capture gives it (`InputCapture.inputRefusal`), so an imported input past
//! the capture's limits and a live Message past them are refused alike.
//! A reader resumes through begin, at `next_ordinal`; the item there, re-sent after a crash, finds
//! each commit that already landed answering so, and lands what is left: an opening answering `nothing_to_answer` means the settlement landed, and the
//! results are what remains; a result answering `unknown_call` already landed, and is skipped.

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

/// The scratch ordinals an item's part spool and index take, which are the ordinals a live
/// Message's parts take under the same request number (`wire_request.anonymousPartFile`).
const parts_spool_ordinal = 250;
const parts_index_ordinal = 251;

/// What this importer does not land yet. Every other refusal keeps the name its own owner gave it.
pub const Refusal = enum {
    /// The reader declared a hub version this Host does not read; only `transcript/1` lands.
    unsupported_transcript_version,
    /// The source names the Store keys an import by are empty or too long.
    invalid_source,
    /// A call names something that is no tool name here, so no record can hold it.
    invalid_tool_name,
    /// One item names more distinct tools than a tool set holds.
    too_many_calls,
    /// The Session's connection serves no wire format, so the item cannot be framed.
    session_unrouted,
    /// The Host framed the item and its own decoder would not read it back.
    framing_rejected,
    /// Another writer settled the item's Operation first.
    settlement_stale,
    /// The command key of a user item names another item's content.
    conflict,
};

/// What a finished imported call whose source recorded no output resolves with. A result's text is
/// never empty in the Store, and an imported result says what the source recorded, so it says that.
pub const no_recorded_output = "The source of this imported history recorded no output for this call.";

/// What a head whose source recorded no summary anchors its compaction with. A compaction's
/// summary is never empty in the Store, so a source that cleared its context without writing one
/// says that instead; what it drops it still drops.
pub const no_recorded_summary = "The source of this imported history cleared the model's context here and recorded no summary of what came before.";

pub const Begun = struct { import_id: u64, next_ordinal: u64, sealed: bool };
pub const Landed = struct { dropped_reasoning: u64 };
pub const Sealed = struct { sealed: bool, landed: u64 };

/// What one door answers: the facts to render, or the name of the rule that refused the request.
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
    /// The Host's scratch directory, which holds the framed item while the decoder reads it.
    scratch_path: []const u8,
    budget: ScratchBudget,
    /// A scratch name this door could not unlink; its owner reclaims it later.
    retained_scratch: *?named_scratch.Owner,
    /// The provider routes, which fix each connection's wire format.
    served: *const protocol.Served,
    /// This request's number, which names the scratch files one item's parts are captured in.
    request_number: u64,
    faults: store_module.Faults = .{},

    pub fn begin(self: *Importer, command: *const @FieldType(wire_request.Request, "history_import_begin")) !Answer(Begun) {
        if (command.transcript_version != import_transcript.version) return .{ .refused = @tagName(Refusal.unsupported_transcript_version) };
        const answer = self.store.beginHistoryImport(command.session.slice(), .{
            .system = command.source.system.slice(),
            .version = command.source.version.slice(),
            .id = command.source.id.slice(),
        }, command.transcript_version, self.faults) catch |err| switch (err) {
            error.InvalidHistoryImport => return .{ .refused = @tagName(Refusal.invalid_source) },
            else => |remaining| return remaining,
        };
        return switch (answer) {
            .begun => |begun| .{ .answered = .{ .import_id = begun.import_id, .next_ordinal = begun.next_ordinal, .sealed = begun.sealed } },
            .refused => |reason| .{ .refused = @tagName(reason) },
        };
    }

    pub fn seal(self: *Importer, command: *const @FieldType(wire_request.Request, "history_import_seal")) !Answer(Sealed) {
        const answer = try self.store.sealHistoryImport(command.import_id, command.item_count, self.faults);
        return switch (answer) {
            .sealed => .{ .answered = .{ .sealed = true, .landed = command.item_count } },
            .count_mismatch => |mismatch| .{ .answered = .{ .sealed = false, .landed = mismatch.landed } },
            .import_not_found => .{ .refused = @tagName(std.meta.activeTag(answer)) },
        };
    }

    pub fn landItem(self: *Importer, command: *const @FieldType(wire_request.Request, "history_import_item")) !Answer(Landed) {
        if (command.item.length > import_transcript.max_line_bytes) return .{ .refused = @tagName(import_transcript.Refusal.too_large) };
        const line = try self.allocator.alloc(u8, @intCast(command.item.length));
        defer self.allocator.free(line);
        const file = command.item.file orelse return error.MissingContentCustody;
        if (try file.readPositionalAll(self.io, line, 0) != line.len) return error.UnexpectedEndOfFile;
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const item = switch (try import_transcript.parseItem(arena, command.ordinal, line)) {
            .item => |value| value,
            .refused => |reason| return .{ .refused = @tagName(reason) },
        };
        const step: Step = .{ .import_id = command.import_id, .ordinal = command.ordinal };
        const session = command.session.slice();
        return switch (item) {
            .user => |parts| self.landUser(arena, session, step, parts),
            .instructions => |text| self.landInstructions(session, step, text),
            .assistant => self.landAssistant(arena, session, step, &item.assistant),
            .head => self.landHead(arena, session, step, &item.head),
        };
    }

    /// The Session's wire format and model, which every item the Host frames is framed for.
    fn routeOf(self: *Importer, session: []const u8, observation: *store_module.SessionObservation) !Answer(protocol.Codec) {
        try self.store.inspectSession(session, observation);
        if (!observation.found) return .{ .refused = @tagName(store_module.HistoryImport.Refusal.session_not_found) };
        const provider = observation.provider orelse return .{ .refused = @tagName(Refusal.session_unrouted) };
        const codec = self.served.codecOf(provider.slice()) orelse return .{ .refused = @tagName(Refusal.session_unrouted) };
        return .{ .answered = codec };
    }

    /// A user item is the Session's next Message, keyed by its step: a repeat replays it. An item
    /// holding an image is captured first, so the Message stores the part list a live Message's
    /// parts store, and the capture stays open until the Store has read the loan. An all-text item
    /// is its text parts joined, as every landed import's Message already is.
    fn landUser(self: *Importer, arena: std.mem.Allocator, session: []const u8, step: Step, parts: []const import_transcript.Part) !Answer(Landed) {
        var capture: InputCapture = undefined;
        var captured: ?InputCapture.Loan = null;
        defer if (captured != null) capture.close();
        var command: wire_request.MessageCommand = .{};
        if (imaged(parts)) {
            captured = try self.captureParts(&capture, parts);
        } else {
            const text = try joinedText(arena, parts);
            command.text = .{ .state = .value, .borrowed = text.ptr, .length = text.len, .digest = protocol.contentDigest(text) };
        }
        var key_buffer: [Step.max_key_bytes]u8 = undefined;
        command.session.set(session) catch return error.InvalidSession;
        command.key.set(step.key(&key_buffer)) catch unreachable;
        return switch (try self.store.appendImportedMessage(&command, captured, step, self.faults)) {
            .accepted => .{ .answered = .{ .dropped_reasoning = 0 } },
            .rejected => |rejected| .{ .refused = @tagName(rejected.code) },
            .conflict => .{ .refused = @tagName(Refusal.conflict) },
            .infrastructure_failure => error.CanonicalStoreFailure,
        };
    }

    /// An instructions item is the Session's next instructions revision, keyed by its step: a
    /// repeat replays it, and the last one landed is the system prompt the Session holds. The
    /// revision is projected into the history at the next item that opens an Operation, in the
    /// order native Rui gives a pending configuration.
    fn landInstructions(self: *Importer, session: []const u8, step: Step, text: []const u8) !Answer(Landed) {
        var key_buffer: [Step.max_key_bytes]u8 = undefined;
        var command: wire_request.ConfigureCommand = .{};
        command.session.set(session) catch return error.InvalidSession;
        command.key.set(step.key(&key_buffer)) catch unreachable;
        command.configuration.instructions = .{
            .state = .value,
            .borrowed = text.ptr,
            .length = text.len,
            .digest = protocol.contentDigest(text),
        };
        return switch (try self.store.configureImported(&command, step, self.faults)) {
            .accepted => .{ .answered = .{ .dropped_reasoning = 0 } },
            .rejected => |rejected| .{ .refused = @tagName(rejected.code) },
            .conflict => .{ .refused = @tagName(Refusal.conflict) },
            .infrastructure_failure => error.CanonicalStoreFailure,
        };
    }

    /// An assistant item opens one Operation, settles it from the framed item, then resolves each
    /// call's recorded result in order. The item landed when the settlement committed or one of
    /// its results did; an opening with nothing to answer and no result left is no item at all.
    fn landAssistant(self: *Importer, arena: std.mem.Allocator, session: []const u8, step: Step, assistant: *const import_transcript.Assistant) !Answer(Landed) {
        var observation: store_module.SessionObservation = undefined;
        const codec = switch (try self.routeOf(session, &observation)) {
            .answered => |found| found,
            .refused => |reason| return .{ .refused = reason },
        };

        const offered = switch (try importedToolSet(arena, assistant.replies)) {
            .set => |set| set,
            .refused => |reason| return .{ .refused = @tagName(reason) },
        };
        const tool_set_id = store_module.opening.saveImportedToolSet(self.store, &offered) catch |err| switch (err) {
            error.InvalidHostToolSet => return .{ .refused = @tagName(Refusal.invalid_tool_name) },
            else => |remaining| return remaining,
        };

        var landed: Landed = .{ .dropped_reasoning = 0 };
        var settled = false;
        switch (try self.store.openImportedOperation(session, step, tool_set_id, self.faults)) {
            .opened => |binding| {
                const framed = try import_output.frame(arena, codec, observation.model.slice(), assistant);
                switch (try self.settleFramed(binding, codec, session, step, framed)) {
                    .answered => {},
                    .refused => |reason| return .{ .refused = reason },
                }
                landed.dropped_reasoning = framed.dropped_reasoning;
                settled = true;
            },
            // A crash after the settlement committed: the Turn waits on the item's calls, so its
            // results are what is left to land.
            .refused => |reason| switch (reason) {
                .nothing_to_answer => {},
                .not_next, .tools_not_imported, .head_before_input => return .{ .refused = @tagName(reason) },
            },
        }

        var resolved = false;
        for (assistant.replies) |reply| {
            if (reply != .call) continue;
            switch (try self.resolveCall(arena, session, step, &reply.call)) {
                .answered => |landed_result| resolved = resolved or landed_result,
                .refused => |reason| return .{ .refused = reason },
            }
        }
        if (!settled and !resolved) return .{ .refused = @tagName(store_module.ImportOpen.Refusal.nothing_to_answer) };
        return .{ .answered = landed };
    }

    /// A head item is one imported compaction. Its Operation opens floored below the first row the
    /// item it keeps from wrote, and its summary, framed as the one text reply a Host summary is
    /// and settled through the live decoder, becomes the anchor the next request starts at: an
    /// imported chat reads from its newest summary on, as one Rui compacted itself does. A head
    /// offers an empty imported tool set, since it names no call.
    fn landHead(self: *Importer, arena: std.mem.Allocator, session: []const u8, step: Step, head: *const import_transcript.Head) !Answer(Landed) {
        var observation: store_module.SessionObservation = undefined;
        const codec = switch (try self.routeOf(session, &observation)) {
            .answered => |found| found,
            .refused => |reason| return .{ .refused = reason },
        };
        const offered = (try importedToolSet(arena, &.{})).set;
        const tool_set_id = store_module.opening.saveImportedToolSet(self.store, &offered) catch |err| switch (err) {
            error.InvalidHostToolSet => return .{ .refused = @tagName(Refusal.invalid_tool_name) },
            else => |remaining| return remaining,
        };
        const binding = switch (try self.store.openImportedHead(session, step, tool_set_id, head.first_kept, self.faults)) {
            .opened => |opened| opened,
            .refused => |reason| return .{ .refused = @tagName(reason) },
        };
        const framed = try import_output.frameSummary(arena, codec, observation.model.slice(), head.summary orelse no_recorded_summary);
        return switch (try self.settleFramed(binding, codec, session, step, framed)) {
            .answered => .{ .answered = .{ .dropped_reasoning = 0 } },
            .refused => |reason| .{ .refused = reason },
        };
    }

    /// Resolves one call of an assistant item with what the source recorded for it, answering
    /// whether that result landed here. A result holding an image is captured first, and the
    /// capture stays open until the Store has read it.
    fn resolveCall(self: *Importer, arena: std.mem.Allocator, session: []const u8, step: Step, call: *const import_transcript.Call) !Answer(bool) {
        var capture: InputCapture = undefined;
        var captured: ?InputCapture.Loan = null;
        defer if (captured != null) capture.close();
        if (imaged(call.parts)) captured = try self.captureParts(&capture, call.parts);
        const recorded = try recordedResult(arena, call, captured);
        return switch (try self.store.resolveImportedCall(session, step, call.call_id, recorded, self.faults)) {
            .resolved => .{ .answered = true },
            // Its result already landed, or the settlement left nothing waiting on it.
            .refused => |reason| switch (reason) {
                .unknown_call => .{ .answered = false },
                .not_next => .{ .refused = @tagName(reason) },
            },
        };
    }

    /// Captures `parts` as the one input they are, in this request's own spool and index: the
    /// capture a live Message or tool result takes, so the Store stores an imported image exactly
    /// as it stores a native one. The caller closes `capture` once the Store has read the loan.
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
                // The hub read this format from the bytes, so the capture's scanner reads it back.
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

    /// Settles the item's Operation from `framed`, read back through the live decoder so an
    /// imported answer and its calls are stored exactly like a live one.
    fn settleFramed(self: *Importer, binding: store_module.AttemptBinding, codec: protocol.Codec, session: []const u8, step: Step, framed: import_output.Framed) !Answer(void) {
        // The framed item stands in for the provider's response, so it takes the scratch names a
        // live response takes; each file is unlinked as it is created, so the name is free again.
        var response_buffer: [96]u8 = undefined;
        var metadata_buffer: [96]u8 = undefined;
        const response_name = named_scratch.NumericName.response.format(&response_buffer, binding.operation_id, binding.attempt_ordinal) catch unreachable;
        const metadata_name = named_scratch.NumericName.@"response-metadata".format(&metadata_buffer, binding.operation_id, binding.attempt_ordinal) catch unreachable;
        // A full shared budget is the Host's own storage limit, under the name every door that
        // spools a caller's bytes answers it by (`wire_request.zig`), which is answered 507.
        if (!self.budget.allocate(framed.bytes.len)) return error.ScratchCapacityExhausted;
        defer self.budget.release(framed.bytes.len);
        const source = try self.openScratch(response_name);
        defer source.close(self.io);
        try source.writeStreamingAll(self.io, framed.bytes);

        var metadata = try output_format.OutputMetadataWriter.init(self.io, self.scratch_path, metadata_name, self.budget, .{}, self.retained_scratch);
        defer metadata.deinit();
        const workspace = try createUnfilled(self.allocator, Workspace);
        defer self.allocator.destroy(workspace);
        try workspace.event_data.init(self.io, self.scratch_path, response_name, self.budget, false, self.retained_scratch);
        defer workspace.event_data.deinit();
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
            .rejected => return .{ .refused = @tagName(Refusal.framing_rejected) },
        };
        const validated = &accepted.output;
        const output: store_module.ValidatedOutput = .{
            .source = validated.source,
            .source_length = validated.source_length,
            .metadata = metadata.file,
            .item_count = validated.item_count,
            .call_count = validated.call_count,
            .answer_item_ordinal = validated.answer_item_ordinal,
            .answer_length = validated.answer_length,
            .answer_digest = validated.answer_digest,
            .response_id = validated.evidence.response_id,
            .model_evidence = accepted.model_evidence,
            .request_id = .{},
        };
        self.store.settleImportedOperation(binding, &output, .{
            .session = session,
            .step = step,
            .dropped_reasoning = framed.dropped_reasoning,
        }, self.faults) catch |err| switch (err) {
            error.StaleAttemptBinding => return .{ .refused = @tagName(Refusal.settlement_stale) },
            else => |remaining| return remaining,
        };
        return .{ .answered = {} };
    }

    /// One scratch file under `name`, unlinked as it is created so only this Host holds it.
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

/// What the decoder reads one framed item with: too large for a reply's stack.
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

/// The set an imported Operation offers: one record per distinct call name of `replies`, in name
/// order, each owned `imported`, so its calls are recorded authorized and nothing ever runs them.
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
    if (distinct > tool_record.max_host_tool_records) return .{ .refused = .too_many_calls };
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

/// What the source recorded for `call`, as the Store resolves it: `captured` when its result holds
/// an image, else its text parts joined. A call the source lost resolves with the imported
/// runner's own text, which the Store writes.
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

/// Whether a part list holds an image, which only a capture can carry into the Store.
fn imaged(parts: []const import_transcript.Part) bool {
    for (parts) |part| if (part == .image) return true;
    return false;
}

/// The text of an imported part list that holds no image: its text parts in order, one line each.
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
    // The Store takes the set as it is, so it holds every rule a saved set must.
    try std.testing.expect(offered.valid());

    // An item without calls offers an empty set, which still opens its Operation.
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

    // A finished call whose result holds no part still resolves, since the Store refuses empty text.
    const silent = testCall("c3", "read_file", .succeeded, &.{});
    try std.testing.expectEqualStrings(no_recorded_output, (try recordedResult(arena, &silent.call, null)).succeeded.text);

    // A call the source lost resolves with the imported runner's own text, which the Store writes.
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
    // Capturing an item's parts reaches no Store and no route, so this importer holds neither.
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
    // Two parts, so the input is a part list and not one text value: the image forces the manifest.
    try std.testing.expectEqual(@as(u32, 2), loan.count);
    try std.testing.expectEqual(@as(?InputCapture.Loan.TextIdentity, null), loan.single_text);

    var cursor = loan.cursor();
    const text = (try cursor.next()).?;
    try std.testing.expect(text.kind == .text);
    try std.testing.expectEqual(@as(u64, "look".len), text.range.length);
    try std.testing.expectEqual(@import("content_string.zig").digest("look"), text.range.digest);
    const pictured = (try cursor.next()).?;
    // The image's semantic metadata is the capture's own scan of the bytes, as a live image's is.
    try std.testing.expectEqual(@import("input_media.zig").Metadata{ .format = .png, .width = 1, .height = 1 }, pictured.kind.image.media);
    try std.testing.expectEqual(@as(?@import("input_parts.zig").Name, null), pictured.kind.image.name);
    try std.testing.expectEqual(@as(u64, png.len), pictured.range.length);
    try std.testing.expectEqual(@import("content_string.zig").digest(png), pictured.range.digest);
    try std.testing.expect((try cursor.next()) == null);
    try std.testing.expect(used.load(.acquire) != 0);

    // The spool and index were unlinked as they were created, so closing the capture ends the charge.
    capture.close();
    try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    try std.testing.expect(retained == null);
}
