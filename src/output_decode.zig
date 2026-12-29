const std = @import("std");
const codec_abi = @import("codec_abi.zig");
const codecs = @import("codecs.zig");
const connection = @import("connection.zig");
const error_response = @import("error_response.zig");
const execution = @import("execution.zig");
const failure_class = @import("failure_class.zig");
const failure_report = @import("failure_report.zig");
const json = @import("codecs/json.zig");
const named_scratch = @import("named_scratch.zig");
const outcome_code = @import("outcome_code.zig");
const output_format = @import("output_format.zig");
const pages = @import("os/pages.zig");
const protocol = @import("protocol.zig");
const sse_staging = @import("sse_staging.zig");
const ScratchBudget = @import("ScratchBudget.zig");
const transport_policy = @import("transport_policy.zig");

pub const Decode = struct {
    classify: codecs.ClassifyScratch,
    found: codec_abi.ErrorBody,
};

pub const ProviderFailure = struct {
    resets_at: ?u64 = null,
    refusal: ?transport_policy.Refusal,
    report: failure_report.Report,

    pub fn clear(self: *ProviderFailure) void {
        self.resets_at = null;
        self.refusal = null;
        self.report.clear();
    }
};

pub noinline fn classify(decode: *Decode, codec: protocol.Codec, effort_input: ?u32, io: std.Io, body: std.Io.File, length: u64, status: u16, rules: []const connection.RefusalRule, failure: *ProviderFailure) execution.ErrorResponse {
    failure.clear();
    if (status < 400 or status >= 600) return .ordinary;
    const bytes = pages.mapReadOnly(io, body, length) catch |err| return .{ .unreadable = switch (err) {
        error.FileShorter => error.ShortSealedRead,
        else => err,
    } };
    defer pages.unmapReadOnly(bytes);
    const found = &decode.found;
    codecs.classify(codec, &decode.classify, bytes, found);
    readReport(&failure.report, bytes, found.report);
    const verdict = error_response.judge(.{
        .status = status,
        .bytes = bytes,
        .rules = rules,
        .effort_change_refused = codecs.effortChangeRefused(codec, &decode.classify, status, bytes, effort_input),
        .found = found,
    });
    failure.refusal = verdict.refusal;
    return verdict.response;
}

pub fn errorReport(codec: protocol.Codec, scratch: *codecs.ClassifyScratch, bytes: []const u8, report: *failure_report.Report) ?codec_abi.Refusal {
    var found: codec_abi.ErrorBody = undefined;
    codecs.classify(codec, scratch, bytes, &found);
    readReport(report, bytes, found.report);
    return found.refusal;
}

fn readReport(report: *failure_report.Report, bytes: []const u8, ranges: codec_abi.ReportRanges) void {
    for ([_]*failure_report.Part{ &report.code, &report.message }, [_]?codec_abi.ReportRange{ ranges.code, ranges.message }) |part, range| {
        part.clear();
        if (range) |found| readPart(bytes[@intCast(found.start)..][0..@intCast(found.length)], found.escape, part);
    }
}

fn readPart(bytes: []const u8, escape: codec_abi.Escape, part: *failure_report.Part) void {
    var source: SliceSource = .{ .bytes = bytes };
    decodeInto(&source, escape, part) catch part.clear();
    part.finish();
}

fn decodeInto(source: *SliceSource, escape: codec_abi.Escape, part: *failure_report.Part) !void {
    while (!source.done()) {
        var scalar: [4]u8 = undefined;
        const count = switch (escape) {
            .verbatim => verbatim: {
                scalar[0] = try source.next();
                break :verbatim 1;
            },
            .json_string_v1 => try output_format.decodeScalar(source, &scalar),
        };
        if (!part.append(scalar[0..count])) return;
    }
}

const SliceSource = struct {
    bytes: []const u8,
    position: usize = 0,

    fn done(self: *const SliceSource) bool {
        return self.position == self.bytes.len;
    }

    pub fn take(self: *SliceSource) !u8 {
        const byte = try self.next();
        return if (byte < 0x20) error.InvalidEncodedString else byte;
    }

    fn next(self: *SliceSource) !u8 {
        if (self.done()) return error.InvalidEncodedString;
        defer self.position += 1;
        return self.bytes[self.position];
    }
};

pub const max_evidence_bytes = 256;

pub const Evidence = struct {
    response_id: protocol.Bounded(max_evidence_bytes),
    served_model: protocol.Bounded(protocol.max_model_bytes),
};

pub const Rejection = @import("output_rejection.zig").Location;

pub const Validated = struct {
    returned_effort: ?codec_abi.ReplayEffort = null,
    source: std.Io.File,
    source_length: u64,
    item_count: u64,
    call_count: u64,
    answer_item_ordinal: ?u64,
    answer_length: u64,
    answer_digest: [32]u8,
    ending: codec_abi.Ending,
    evidence: Evidence,
};

pub const EventData = struct {
    io: std.Io,
    file: std.Io.File,
    budget: ScratchBudget,
    length: u64 = 0,
    charged: u64 = 0,

    pub fn init(self: *EventData, io: std.Io, scratch_path: []const u8, name: []const u8, budget: ScratchBudget, fail_unlink: bool, retained: *?named_scratch.Owner) !void {
        const file = try open(io, scratch_path, name, fail_unlink, retained);
        self.* = .{ .io = io, .file = file, .budget = budget };
    }

    pub fn open(io: std.Io, scratch_path: []const u8, name: []const u8, fail_unlink: bool, retained: *?named_scratch.Owner) !std.Io.File {
        retained.* = null;
        var scratch = try std.Io.Dir.cwd().openDir(io, scratch_path, .{});
        defer scratch.close(io);
        const file = try scratch.createFile(io, name, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600) });
        if (fail_unlink) {
            retained.* = .init(io, file, null, name, null, 0, .injected_failure);
            return error.InjectedEventDataUnlinkFailure;
        }
        scratch.deleteFile(io, name) catch |err| {
            retained.* = .init(io, file, null, name, null, 0, .native);
            return err;
        };
        return file;
    }

    pub fn append(self: *EventData, newline: bool, bytes: []const u8) !void {
        const separator: []const u8 = if (newline) "\n" else "";
        try self.charge(separator.len + bytes.len);
        try self.writeCharged(separator, bytes);
    }

    fn charge(self: *EventData, total: u64) !void {
        if (!self.budget.allocate(total)) return error.EventDataScratchExhausted;
        self.charged += total;
    }

    fn uncharge(self: *EventData, total: u64) void {
        self.budget.release(total);
        self.charged -= total;
    }

    fn writeCharged(self: *EventData, separator: []const u8, bytes: []const u8) !void {
        const total = separator.len + bytes.len;
        var written: usize = 0;
        while (written < total) {
            const header = separator[@min(written, separator.len)..];
            const rest = bytes[written - (separator.len - header.len) ..];
            written += self.file.writePositional(self.io, &.{ header, rest }, self.length + written) catch return error.EventDataWriteFailed;
        }
        self.length += total;
    }

    pub fn truncate(self: *EventData, start: u64) !void {
        std.debug.assert(start <= self.length);
        self.file.setLength(self.io, start) catch return error.EventDataWriteFailed;
        const dropped = self.length - start;
        self.budget.release(dropped);
        self.charged -= dropped;
        self.length = start;
    }

    pub fn shiftDown(self: *EventData, start: u64, from: u64) !void {
        std.debug.assert(start <= from and from <= self.length);
        const count = self.length - from;
        var chunk: [4096]u8 = undefined;
        var moved: u64 = 0;
        while (moved < count) {
            const size: usize = @intCast(@min(chunk.len, count - moved));
            const got = self.file.readPositionalAll(self.io, chunk[0..size], from + moved) catch return error.EventDataMoveFailed;
            if (got != size) return error.EventDataMoveFailed;
            self.file.writePositionalAll(self.io, chunk[0..size], start + moved) catch return error.EventDataMoveFailed;
            moved += size;
        }
        try self.truncate(start + count);
    }

    pub fn seal(self: *EventData) !void {
        const length = self.file.length(self.io) catch return error.EventDataSealFailed;
        if (length != self.length) return error.EventDataSealFailed;
    }

    pub fn empty(self: *EventData) !void {
        defer self.* = undefined;
        defer self.budget.release(self.charged);
        self.file.setLength(self.io, 0) catch return error.EventDataWriteFailed;
    }

    pub fn deinit(self: *EventData) void {
        self.file.close(self.io);
        self.budget.release(self.charged);
    }
};

pub fn isWhitespace(scalar: u21) bool {
    return switch (scalar) {
        0x09...0x0d, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

pub const AnswerSelection = struct {
    ordinal: ?u64 = null,
    length: u64 = 0,
    digest: [32]u8,
    phased: bool = false,
    finals: u64 = 0,

    pub const Message = struct {
        ordinal: u64,
        phase: codec_abi.Phase,
        length: u64,
        digest: [32]u8,
        non_whitespace: bool,
    };

    pub fn accept(self: *AnswerSelection, message: *const Message) void {
        const phase = message.phase;
        if (phase != .unphased) self.phased = true;
        if (phase == .final_answer) self.finals += 1;
        if (phase == .final_answer or (!self.phased and phase == .unphased)) {
            self.ordinal = message.ordinal;
            self.length = if (message.non_whitespace) message.length else 0;
            self.digest = if (message.non_whitespace) message.digest else protocol.contentDigest("");
        } else if (self.phased and self.finals == 0) {
            self.ordinal = null;
            self.length = 0;
            self.digest = protocol.contentDigest("");
        }
    }
};

pub const Interpret = struct {
    scratch: codecs.InterpretScratch,
    grammar: Grammar,
    stream: codecs.Stream,
};

pub const Interpretation = union(enum) {
    accepted: struct {
        output: Validated,
        model_evidence: protocol.Bounded(775),
    },
    rejected: Rejected,
};

pub const Rejected = struct {
    resets_at: ?u64 = null,
    reason: anyerror,
    code: []const u8,
    location: Rejection,
    kind: execution.FailureKind = .permanent,

    pub fn format(self: Rejected, buffer: *[512]u8) []const u8 {
        if (self.resets_at) |reset| if (transport_policy.Quota.ofFailureCode(self.code)) |refusal|
            return (transport_policy.Quota{ .refusal = refusal, .resets_at = reset }).format(buffer);
        return self.location.format(self.reason, buffer);
    }
};

pub const ModelObservations = struct {
    openai: []const u8 = "",
    alternate: []const u8 = "",
};

pub noinline fn interpret(
    storage: *Interpret,
    codec: protocol.Codec,
    io: std.Io,
    source_file: std.Io.File,
    source_length: u64,
    metadata: *output_format.OutputMetadataWriter,
    event_data: *EventData,
    operation: output_format.ModelOperationKind,
    models: ModelObservations,
    provider_failure: *ProviderFailure,
    out: *Interpretation,
) void {
    out.* = .{ .accepted = .{
        .output = .{
            .source = event_data.file,
            .source_length = 0,
            .item_count = 0,
            .call_count = 0,
            .answer_item_ordinal = null,
            .answer_length = 0,
            .answer_digest = @splat(0),
            .ending = .whole,
            .evidence = .{ .response_id = .{ .len = 0 }, .served_model = .{ .len = 0 } },
        },
        .model_evidence = .{ .len = 0 },
    } };
    const accepted = &out.accepted;
    var rejection: Rejection = .{};
    read(storage, codec, io, source_file, source_length, metadata, event_data, operation, &rejection, provider_failure, &accepted.output) catch |err| {
        out.* = .{
            .rejected = .{
                .reason = err,
                .code = if (provider_failure.refusal) |refusal| transport_policy.refusalCode(refusal) else failureCode(err),
                .location = rejection,
                .resets_at = provider_failure.resets_at,
                .kind = switch (err) {
                    error.ContextOverflow => .context_overflow,
                    error.TemporaryProviderFailure, error.ProviderConnectionClosed => .temporary,
                    else => .permanent,
                },
            },
        };
        return;
    };
    @import("model_evidence.zig").encode(&accepted.model_evidence, accepted.output.evidence.served_model.slice(), models.openai, models.alternate);
}

fn read(
    storage: *Interpret,
    codec: protocol.Codec,
    io: std.Io,
    source_file: std.Io.File,
    source_length: u64,
    metadata: *output_format.OutputMetadataWriter,
    event_data: *EventData,
    operation: output_format.ModelOperationKind,
    rejection: *Rejection,
    provider_failure: *ProviderFailure,
    validated: *Validated,
) !void {
    provider_failure.clear();
    const capture = pages.mapReadOnly(io, source_file, source_length) catch |err| return switch (err) {
        error.FileShorter => error.ShortSealedRead,
        else => err,
    };
    defer pages.unmapReadOnly(capture);
    const events = pages.mapReadOnlyAhead(event_data.file, source_length) catch return error.EventDataMapFailed;
    defer pages.unmapReadOnly(events);
    const grammar = &storage.grammar;
    grammar.begin(codec, metadata, operation, rejection, provider_failure, &validated.evidence);
    const stream = &storage.stream;
    const kind: codec_abi.Operation = switch (operation) {
        .assistant_response => .assistant_response,
        .compaction => .compaction,
    };
    codecs.begin(stream, codec, kind);
    var sse: SseEvents = .{ .scratch = &storage.scratch, .stream = stream, .grammar = grammar, .event_data = event_data, .events = events };
    consume(&sse, capture, rejection) catch |err| {
        if (err != error.InvalidProviderIndex or !codecs.supportsIndexed(codec)) return err;
        try retryIndexed(&sse, capture, kind, rejection);
    };
    try event_data.seal();
    validated.source_length = event_data.length;
    validated.item_count = grammar.item_count;
    validated.returned_effort = grammar.returned_effort;
    validated.call_count = grammar.call_count;
    validated.answer_item_ordinal = grammar.answer.ordinal;
    validated.answer_length = grammar.answer.length;
    validated.answer_digest = grammar.answer.digest;
    validated.ending = grammar.ending;
}

noinline fn retryIndexed(first: *SseEvents, capture: []const u8, kind: codec_abi.Operation, rejection: *Rejection) !void {
    var plan: IndexedPlan = .{};
    const grammar = first.grammar;
    const stream = first.stream;
    var sse: SseEvents = .{ .scratch = first.scratch, .stream = stream, .grammar = grammar, .event_data = first.event_data, .events = first.events, .plan = &plan };
    codecs.begin(stream, grammar.codec, kind);
    var ignored: Rejection = .{};
    consume(&sse, capture, &ignored) catch |err| switch (err) {
        error.ReplayProviderFailure => {},
        else => return error.InvalidProviderIndex,
    };
    if (plan.count == 0) return error.InvalidProviderIndex;
    try grammar.metadata.discard();
    try sse.event_data.truncate(0);
    grammar.begin(grammar.codec, grammar.metadata, grammar.operation, rejection, grammar.provider_failure, grammar.evidence);
    codecs.begin(stream, grammar.codec, kind);
    plan.planning = false;
    try consume(&sse, capture, rejection);
    if (plan.group != plan.count) return error.IncompleteProviderOutput;
}

fn consume(sse: *SseEvents, capture: []const u8, rejection: *Rejection) !void {
    var lines: SseLines = .init(capture);
    while (lines.next()) |line| {
        rejection.* = .{ .byte_offset = line.start };
        switch (line.kind) {
            .blank => try sse.end(),
            .data => |data| try sse.data(data.payload, data.start),
            .other => {},
        }
    }
    if (sse.lines != 0) return error.IncompleteSseEvent;
    if (codecs.finish(sse.stream)) |reason| return reasonError(reason);
    if (sse.plan) |plan| if (plan.planning) return;
    if (sse.whole_start != sse.event_data.length) return error.IncompleteSseEvent;
}

const SseLines = struct {
    bytes: []const u8,
    position: usize,

    const Line = struct { start: usize, kind: Kind };
    const Kind = union(enum) {
        blank,
        data: struct { payload: []const u8, start: u64 },
        other,
    };

    fn init(bytes: []const u8) SseLines {
        return .{ .bytes = bytes, .position = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) 3 else 0 };
    }

    fn next(self: *SseLines) ?Line {
        if (self.position >= self.bytes.len) return null;
        const start = self.position;
        const end = lineEnd(self.bytes, start);
        self.position = end;
        if (self.position < self.bytes.len) {
            self.position += 1;
            if (self.bytes[end] == '\r' and self.position < self.bytes.len and self.bytes[self.position] == '\n') self.position += 1;
        }
        const line = self.bytes[start..end];
        if (line.len == 0) return .{ .start = start, .kind = .blank };
        if (!std.mem.eql(u8, line, "data") and !std.mem.startsWith(u8, line, "data:")) return .{ .start = start, .kind = .other };
        var skip: usize = @min(line.len, "data:".len);
        if (line.len > skip and line[skip] == ' ') skip += 1;
        return .{ .start = start, .kind = .{ .data = .{ .payload = line[skip..], .start = start + skip } } };
    }
};

test "server-sent event lines: a byte order mark, every line ending, data with and without its space, other fields" {
    const Want = union(enum) { blank, data: []const u8, other };
    const Case = struct { bytes: []const u8, want: []const Want };
    const cases = [_]Case{
        .{ .bytes = "", .want = &.{} },
        .{ .bytes = "\xef\xbb\xbfdata: a\n\n", .want = &.{ .{ .data = "a" }, .blank } },
        .{ .bytes = "data:a\r\ndata:  b\r\rdata\n", .want = &.{ .{ .data = "a" }, .{ .data = " b" }, .blank, .{ .data = "" } } },
        .{ .bytes = "event: x\ndatum: y\n: comment\ndata", .want = &.{ .other, .other, .other, .{ .data = "" } } },
        .{ .bytes = "\r\n\n", .want = &.{ .blank, .blank } },
    };
    for (cases) |case| {
        var lines: SseLines = .init(case.bytes);
        for (case.want) |want| {
            const line = lines.next().?;
            switch (want) {
                .blank => try std.testing.expect(line.kind == .blank),
                .other => try std.testing.expect(line.kind == .other),
                .data => |payload| {
                    try std.testing.expectEqualStrings(payload, line.kind.data.payload);
                    try std.testing.expectEqualStrings(payload, case.bytes[@intCast(line.kind.data.start)..][0..payload.len]);
                },
            }
        }
        try std.testing.expect(lines.next() == null);
    }
}

const IndexedPlan = struct {
    const capacity = 64;
    const Candidate = struct {
        index: u64,
        id: [32]u8,
        name: [32]u8,
        length: u64 = 0,
        overlap: bool = false,
    };
    const Item = struct {
        length: u64,
        start: u64 = 0,
        cursor: u64 = 0,
        limit: u64 = 0,
        end: u64 = 0,
        raw: u64 = 0,
    };
    candidates: [capacity]Candidate = undefined,
    active: usize = 0,
    next_index: u64 = 0,
    last_call: enum { whole, cut, discard } = .whole,
    indices: [capacity]u64 = undefined,
    items: [capacity]Item = undefined,
    count: usize = 0,
    group: usize = 0,
    opened: usize = 0,
    planning: bool = true,

    fn retire(self: *IndexedPlan, n: usize) !void {
        for (self.candidates[0..n]) |call| {
            if (!call.overlap) continue;
            if (self.count == self.items.len) return error.InvalidProviderIndex;
            self.indices[self.count] = call.index;
            self.items[self.count] = .{ .length = call.length };
            self.count += 1;
        }
        self.active -= n;
        std.mem.copyForwards(Candidate, self.candidates[0..self.active], self.candidates[n..][0..self.active]);
    }

    fn measure(self: *IndexedPlan, source: []const u8, entry: codec_abi.Indexed) !void {
        const size = if (entry.arguments) |range| range.length else 0;
        if (entry.index >= self.next_index) {
            const id = entry.id orelse return error.MissingProviderField;
            const name = entry.name orelse return error.MissingProviderField;
            if (id.length == 0 or name.length == 0) return error.EmptyProviderIdentity;
            const identity = Decoded.of(source, id, null, null).digest;
            for (self.candidates[0..self.active]) |call| if (std.mem.eql(u8, &call.id, &identity)) return error.ContradictoryProviderOutput;
            if (self.active == capacity) try self.retire(1);
            self.candidates[self.active] = .{ .index = entry.index, .id = identity, .name = Decoded.of(source, name, null, null).digest, .length = size };
            self.active += 1;
            self.next_index = entry.index + 1;
            return;
        }
        for (self.candidates[0..self.active], 0..) |*call, at| {
            if (entry.index != call.index) continue;
            if (entry.id) |id| if (!std.mem.eql(u8, &Decoded.of(source, id, null, null).digest, &call.id)) return error.ContradictoryProviderOutput;
            if (entry.name) |name| if (!std.mem.eql(u8, &Decoded.of(source, name, null, null).digest, &call.name)) return error.ContradictoryProviderOutput;
            if (at + 1 < self.active) {
                if (size == 0) return error.InvalidProviderIndex;
                for (self.candidates[at..self.active]) |*overlap| overlap.overlap = true;
            }
            call.length += size;
            return;
        }
        return error.InvalidProviderIndex;
    }

    fn place(self: *IndexedPlan, sse: *SseEvents, source: []const u8, normalized: *const codec_abi.Normalized) !void {
        const entry = normalized.indexed.call;
        const at = std.mem.indexOfScalar(u64, self.indices[0..self.count], entry.index) orelse return error.InvalidProviderIndex;
        if (at < self.group or at > self.opened) return error.InvalidProviderIndex;
        const disposition = if (at + 1 == self.count) self.last_call else .whole;
        if (disposition == .discard) return;
        const item = &self.items[at];
        const file = sse.event_data;
        if (at == self.opened) {
            item.start = file.length;
            item.raw = sse.raw_start;
            try appendFragments(file, sse.events.len, source, normalized);
            item.cursor = file.length;
            const ending = codecs.indexedCallEnding(item.length, disposition == .cut);
            if (item.length + ending.len > sse.events.len - file.length) return error.EventDataScratchExhausted;
            try file.charge(item.length);
            file.length += item.length;
            item.limit = file.length;
            try file.append(false, ending);
            item.end = file.length;
            self.opened += 1;
        }
        if (entry.arguments) |range| {
            if (range.length > item.limit - item.cursor) return error.ContradictoryProviderOutput;
            file.file.writePositionalAll(file.io, bytesOf(source, range), item.cursor) catch return error.EventDataWriteFailed;
            item.cursor += range.length;
        }
    }

    fn boundary(self: *IndexedPlan, sse: *SseEvents, normalized: *const codec_abi.Normalized) !void {
        if (self.planning) {
            if (self.active != 0 and self.candidates[self.active - 1].overlap) {
                self.last_call = switch (normalized.indexed) {
                    .finish => |ending| if (ending == .length_limit) .cut else .whole,
                    .provider_error => .discard,
                    else => .whole,
                };
            }
            try self.retire(self.active);
            if (normalized.indexed == .provider_error) return error.ReplayProviderFailure;
            return;
        }
        for (self.items[self.group..self.opened]) |item| if (item.cursor != item.limit) return error.IncompleteProviderOutput;
        for (self.items[self.group..self.opened]) |item| {
            _ = try sse.grammar.event(sse.stream, sse.scratch, sse.events[@intCast(item.start)..@intCast(item.end)], item.start, item.raw);
            sse.whole_start = item.end;
        }
        self.group = self.opened;
    }
};

const SseEvents = struct {
    plan: ?*IndexedPlan = null,
    scratch: *codecs.InterpretScratch,
    stream: *codecs.Stream,
    grammar: *Grammar,
    event_data: *EventData,
    events: []const u8,
    lines: u8 = 0,
    first_line: []const u8 = "",
    staged_start: u64 = 0,
    raw_start: u64 = 0,
    whole_start: u64 = 0,

    fn data(self: *SseEvents, payload: []const u8, start: u64) !void {
        if (self.plan != null and self.lines != 0) return error.UnsupportedNormalizedLayout;
        if (self.lines == 0) {
            self.first_line = payload;
            self.raw_start = start;
        } else {
            if (self.lines == 1) {
                self.staged_start = self.event_data.length;
                if (self.first_line.len != 0) try self.event_data.append(false, self.first_line);
            }
            try self.event_data.append(true, payload);
        }
        self.lines = @min(self.lines + 1, 2);
    }

    fn end(self: *SseEvents) !void {
        if (self.lines == 0) return;
        const staged = self.lines != 1;
        self.lines = 0;
        const source = if (staged) self.events[@intCast(self.staged_start)..@intCast(self.event_data.length)] else self.first_line;
        if (source.len == 0) return;
        while (true) {
            var normalized: codec_abi.Normalized = .{};
            if (self.plan) |plan| {
                codecs.normalizeIndexed(self.stream, self.scratch, source, &normalized, if (plan.planning) &.{} else plan.indices[0..plan.count]);
                switch (normalized.indexed) {
                    .invalid => return error.InvalidProviderIndex,
                    .call => |entry| if (plan.planning) try plan.measure(source, entry) else try plan.place(self, source, &normalized),
                    .none => if (normalized.whole or normalized.len != 0) try plan.boundary(self, &normalized),
                    .finish, .provider_error => try plan.boundary(self, &normalized),
                }
                if (plan.planning or normalized.indexed == .call) {
                    if (normalized.again) continue;
                    break;
                }
            } else codecs.normalize(self.stream, self.scratch, source, &normalized);
            const event: sse_staging.Event = .{
                .staged = staged,
                .source_length = source.len,
                .nothing_pending = self.whole_start == self.event_data.length,
                .pending_from_staged = self.whole_start == self.staged_start,
            };
            switch (try sse_staging.place(&normalized, event)) {
                .by_reference => return self.verbatim(),
                .shift_down => try self.event_data.shiftDown(self.whole_start, self.staged_start),
                .in_place => {},
                .replace => {
                    try self.event_data.truncate(self.whole_start);
                    try appendFragments(self.event_data, self.events.len, source, &normalized);
                },
                .append => try appendFragments(self.event_data, self.events.len, source, &normalized),
                .restart => {
                    self.whole_start = self.event_data.length;
                    try appendFragments(self.event_data, self.events.len, source, &normalized);
                },
            }
            if (normalized.whole) {
                _ = try self.grammar.event(self.stream, self.scratch, self.events[@intCast(self.whole_start)..@intCast(self.event_data.length)], self.whole_start, self.raw_start);
                self.whole_start = self.event_data.length;
            }
            if (!normalized.again) break;
        }
    }

    fn verbatim(self: *SseEvents) !void {
        const line = self.first_line;
        if (self.event_data.length + line.len > self.events.len) return error.EventDataScratchExhausted;
        try self.event_data.charge(line.len);
        switch (try self.grammar.event(self.stream, self.scratch, line, self.whole_start, self.raw_start)) {
            .referenced => try self.event_data.writeCharged("", line),
            .unreferenced => self.event_data.uncharge(line.len),
        }
        self.whole_start = self.event_data.length;
    }
};

fn lineEnd(bytes: []const u8, start: usize) usize {
    const lanes = std.simd.suggestVectorLength(u8) orelse 16;
    const Chunk = @Vector(lanes, u8);
    var at = start;
    while (at + lanes <= bytes.len) : (at += lanes) {
        const chunk: Chunk = bytes[at..][0..lanes].*;
        const ends = (chunk == @as(Chunk, @splat('\r'))) | (chunk == @as(Chunk, @splat('\n')));
        const mask: @Int(.unsigned, lanes) = @bitCast(ends);
        if (mask != 0) return at + @ctz(mask);
    }
    return std.mem.indexOfAnyPos(u8, bytes, at, "\r\n") orelse bytes.len;
}

test "a line ends where the byte-by-byte scan finds the next CR or LF, from every start" {
    var bytes: [200]u8 = undefined;
    const stops = [_]u8{ '\r', '\n' };
    for ([_]usize{ 0, 5, 15, 16, 63, 64, 130, 190, 199 }) |first| {
        for ([_]usize{ 1, 7, 16, 40, 70 }) |gap| {
            for (stops) |one| for (stops) |two| {
                for (&bytes, 0..) |*byte, index| byte.* = ([_]u8{ 'a', 0x0b, 0x0c, 0x0e, 0xff })[index % 5];
                bytes[first] = one;
                if (first + gap < bytes.len) bytes[first + gap] = two;
                for (0..bytes.len + 1) |start| {
                    const expected = std.mem.indexOfAnyPos(u8, &bytes, start, "\r\n") orelse bytes.len;
                    try std.testing.expectEqual(expected, lineEnd(&bytes, start));
                }
            };
        }
    }
}

fn appendFragments(event_data: *EventData, limit: u64, source: []const u8, normalized: *const codec_abi.Normalized) !void {
    for (normalized.slice()) |fragment| {
        const bytes = switch (fragment) {
            .literal => |literal| literal,
            .copy => |range| source[@intCast(range.start)..][0..@intCast(range.length)],
        };
        if (event_data.length + bytes.len > limit) return error.EventDataScratchExhausted;
        try event_data.append(false, bytes);
    }
}

const rejection_facts = @import("output_rejection.zig");
const Failure = rejection_facts.Failure;

pub fn failureCode(err: anyerror) []const u8 {
    return classifyFailure(err).code;
}

pub fn failureCause(err: anyerror) @import("diagnostic.zig").Cause {
    return classifyFailure(err).cause;
}

fn classifyFailure(err: anyerror) Failure {
    return switch (err) {
        error.ContextOverflow => .{ .code = "provider_context_overflow", .cause = .{ .provider = .unknown } },
        error.ReasoningDeadlineExceeded => .{ .code = failure_class.reasoning_deadline_exceeded, .cause = .{ .provider = .unknown } },
        error.ProviderOutputLimit => .{ .code = failure_class.output_limit, .cause = .{ .provider = .unknown } },
        error.TemporaryProviderFailure => .{ .code = "provider_temporary_error", .cause = .{ .provider = .unavailable } },
        error.ProviderConnectionClosed => .{ .code = "provider_transport_failure", .cause = .{ .transport = .connection } },
        error.EventDataScratchExhausted => .{ .code = "response_data_exhausted", .cause = .{ .storage = .capacity } },
        error.EventDataWriteFailed, error.EventDataMoveFailed, error.EventDataSealFailed, error.EventDataMapFailed => .{ .code = "response_data_failed", .cause = .{ .storage = .unavailable } },
        error.ContinuationUnavailable => .{ .code = "continuation_unavailable", .cause = .{ .provider = .unknown } },
        error.MetadataScratchExhausted => .{ .code = "response_metadata_exhausted", .cause = .{ .storage = .capacity } },
        error.InjectedMetadataFailure => .{ .code = "response_metadata_failed", .cause = .{ .storage = .unavailable } },
        else => rejection_facts.classify(std.meta.stringToEnum(rejection_facts.Reason, @errorName(err)) orelse .MalformedProviderOutput),
    };
}

test "settled decoder failures agree with diagnostic evidence for every reason" {
    inline for (comptime std.meta.tags(rejection_facts.Reason)) |reason| {
        const cause = failureCause(@field(anyerror, @tagName(reason)));
        try std.testing.expect(rejection_facts.matches(reason, .{ .cause = cause, .effect = .answered, .status = 200 }));
    }
    try std.testing.expect(failureCause(error.UnsupportedNormalizedLayout).provider == .malformed_output);
    try std.testing.expect(failureCause(error.UnsupportedOutputSchema).provider == .unsupported_output);
}

const Sha256 = std.crypto.hash.sha2.Sha256;

const Bag = struct {
    scope: output_format.BagScope,
    hash: Sha256,
    length: u64,
    members: u64,

    fn reset(self: *Bag, scope: output_format.BagScope) void {
        self.* = .{ .scope = scope, .hash = protocol.contentHasher(), .length = 0, .members = 0 };
    }

    fn add(self: *Bag, data: []const u8, base: u64, member: codec_abi.Range, ordinal: u64, kind: output_format.OutputItemKind) !output_format.OutputMetadataRecord {
        if (self.members != 0) {
            self.hash.update(",");
            self.length += 1;
        }
        self.hash.update(bytesOf(data, member));
        self.length = try std.math.add(u64, self.length, member.length);
        self.members += 1;
        return .{ .tag = .member, .kind = kind, .ordinal = ordinal, .start = base + member.start, .length = member.length, .scope = self.scope };
    }

    fn close(self: *Bag, ordinal: u64, kind: output_format.OutputItemKind) output_format.OutputMetadataRecord {
        return .{ .tag = .extras, .kind = kind, .ordinal = ordinal, .start = 0, .length = 0, .decoded_length = self.length, .content_digest = self.hash.finalResult(), .scope = self.scope };
    }
};

fn bytesOf(data: []const u8, range: codec_abi.Range) []const u8 {
    return data[@intCast(range.start)..][0..@intCast(range.length)];
}

fn digestOf(data: []const u8, range: codec_abi.Range) [32]u8 {
    var hash = protocol.contentHasher();
    hash.update(bytesOf(data, range));
    return hash.finalResult();
}

const Decoded = struct {
    length: u64,
    digest: [32]u8,
    non_whitespace: bool,

    fn of(data: []const u8, range: codec_abi.Range, also: ?*Sha256, kept: ?*protocol.Bounded(max_evidence_bytes)) Decoded {
        var sink: Sink = .{ .hash = protocol.contentHasher(), .also = also, .kept = kept, .length = 0, .non_whitespace = false };
        if (kept) |bounded| bounded.len = 0;
        json.decodeContents(bytesOf(data, range), &sink);
        return .{ .length = sink.length, .digest = sink.hash.finalResult(), .non_whitespace = sink.non_whitespace };
    }

    const Sink = struct {
        hash: Sha256,
        also: ?*Sha256,
        kept: ?*protocol.Bounded(max_evidence_bytes),
        length: u64,
        non_whitespace: bool,

        pub fn append(self: *Sink, bytes: []const u8, scalar: ?u21) void {
            self.hash.update(bytes);
            if (self.also) |hash| hash.update(bytes);
            self.length += bytes.len;
            if (!self.non_whitespace) {
                if (scalar) |value| {
                    self.non_whitespace = !isWhitespace(value);
                } else for (bytes) |byte| if (!isWhitespace(byte)) {
                    self.non_whitespace = true;
                    break;
                };
            }
            if (self.kept) |bounded| {
                @memcpy(bounded.bytes[bounded.len..][0..bytes.len], bytes);
                bounded.len += bytes.len;
            }
        }
    };
};

const unnamed_item_tag_outside_utf8 = "\xffrui.unnamed-output-item.v1";

fn itemIdentity(data: []const u8, range: ?codec_abi.Range, ordinal: u64) [32]u8 {
    const id = range orelse {
        var hash = protocol.contentHasher();
        hash.update(unnamed_item_tag_outside_utf8);
        hash.update(&std.mem.toBytes(std.mem.nativeToLittle(u64, ordinal)));
        return hash.finalResult();
    };
    return Decoded.of(data, id, null, null).digest;
}

const Transcript = struct {
    hash: Sha256 = initial_hash,
    count: u64 = 0,

    const initial_hash = blk: {
        var hash = Sha256.init(.{});
        hash.update("rui.output-transcript.v1");
        break :blk hash;
    };

    fn item(self: *Transcript, kind: output_format.OutputItemKind, id: [32]u8, phase: codec_abi.Phase, cut: bool) void {
        self.hash.update(&.{ 0, @backingInt(kind), @backingInt(phase), @intFromBool(cut) });
        self.hash.update(&id);
        self.count += 1;
    }

    fn recordItem(self: *Transcript, records: *ItemRecords, id: [32]u8, metadata: ?*output_format.OutputMetadataWriter) !void {
        self.item(records.kind, id, records.item.answer_phase, records.item.cut);
        if (records.item.returned_effort) |effort| self.hash.update(&.{@backingInt(effort)});
        while (try records.next()) |record| {
            switch (record.tag) {
                .name, .call_id, .arguments => self.hash.update(&record.content_digest),
                .part => if (records.kind == .message) {
                    self.hash.update(&.{@backingInt(record.part_kind)});
                    self.hash.update(&record.content_digest);
                },
                else => {},
            }
            if (metadata) |writer| try writer.append(&record);
        }
    }

    fn agrees(self: *const Transcript, other: *const Transcript) bool {
        return self.count == other.count and std.mem.eql(u8, &self.hash.peek(), &other.hash.peek());
    }
};

const ItemRecords = struct {
    codec: protocol.Codec,
    data: []const u8,
    item: *const codec_abi.OutputItem,
    base: u64,
    ordinal: u64,
    kind: output_format.OutputItemKind,
    cursor: codec_abi.Cursor,
    bag: *Bag,
    part_bag: *Bag,
    in_part: bool,
    text_hash: *Sha256,
    text_length: u64,
    text_digest: [32]u8,
    non_whitespace: bool,
    stage: Stage,

    const Stage = union(enum) {
        members,
        fields: u8,
        text,
        action,
        targets: struct { call: codec_abi.HostedCall, cursor: codec_abi.HostedCursor, stored: usize },
        pattern: codec_abi.HostedCall,
        done,
    };

    fn start(grammar: *Grammar, data: []const u8, item: *const codec_abi.OutputItem, ordinal: u64) ItemRecords {
        grammar.bag.reset(.item);
        grammar.text_hash = protocol.contentHasher();
        return .{
            .codec = grammar.codec,
            .data = data,
            .item = item,
            .base = grammar.base,
            .ordinal = ordinal,
            .kind = Grammar.outputKind(item.kind),
            .cursor = item.members,
            .bag = &grammar.bag,
            .part_bag = &grammar.part_bag,
            .in_part = false,
            .text_hash = &grammar.text_hash,
            .text_length = 0,
            .text_digest = undefined,
            .non_whitespace = false,
            .stage = .members,
        };
    }

    fn next(self: *ItemRecords) !?output_format.OutputMetadataRecord {
        while (true) switch (self.stage) {
            .members => {
                const member = codecs.nextMember(self.codec, self.data, &self.cursor) orelse return self.closeMembers();
                switch (member) {
                    .bag => |range| return try (if (self.in_part) self.part_bag else self.bag).add(self.data, self.base, range, self.ordinal, self.kind),
                    .part => |opened| return try self.openPart(opened.text, opened.kind, opened.array),
                    .part_end => {
                        self.in_part = false;
                        return self.part_bag.close(self.ordinal, self.kind);
                    },
                    .terminal, .terminal_failed => unreachable,
                }
            },
            .fields => |index| {
                const tags = [_]output_format.OutputRecordTag{ .name, .call_id, .arguments };
                if (index == tags.len) {
                    self.stage = .done;
                    continue;
                }
                const record = self.field(tags[index], self.item.call[index]);
                self.stage = .{ .fields = index + 1 };
                return record;
            },
            .text => {
                self.stage = .done;
                return .{ .tag = .text, .kind = .message, .ordinal = self.ordinal, .start = 0, .length = 0, .decoded_length = self.text_length, .content_digest = self.text_digest };
            },
            .action => {
                const call = codecs.hostedCall(self.codec, self.data, self.item);
                self.stage = .{ .targets = .{ .call = call, .cursor = .{}, .stored = 0 } };
                return .{ .tag = .action, .kind = self.kind, .ordinal = self.ordinal, .start = 0, .length = 0, .action = call.action, .call_failed = call.failed };
            },
            .targets => |*targets| {
                const target = if (targets.stored < codec_abi.max_hosted_targets) codecs.nextHostedTarget(self.codec, self.data, &targets.call, &targets.cursor) else null;
                if (target) |range| {
                    targets.stored += 1;
                    return self.field(.target, range);
                }
                const call = targets.call;
                self.stage = .{ .pattern = call };
            },
            .pattern => |call| {
                const pattern = call.pattern;
                self.stage = .done;
                if (pattern) |range| return self.field(.pattern, range);
            },
            .done => return null,
        };
    }

    fn closeMembers(self: *ItemRecords) output_format.OutputMetadataRecord {
        const record = self.bag.close(self.ordinal, self.kind);
        self.text_digest = self.text_hash.finalResult();
        self.stage = switch (self.kind) {
            .function_call => .{ .fields = 0 },
            .message => .text,
            .web_search_call => .action,
            .reasoning, .compaction, .reasoning_deadline, .current_time_reminder, .clock_call, .clock_call_output, .configuration_update => .done,
        };
        return record;
    }

    fn openPart(self: *ItemRecords, range: codec_abi.Range, part_kind: codec_abi.PartKind, array: codec_abi.PartArray) !output_format.OutputMetadataRecord {
        const message = self.kind == .message;
        const text = Decoded.of(self.data, range, if (message) self.text_hash else null, null);
        if (message) {
            self.text_length = try std.math.add(u64, self.text_length, text.length);
            self.non_whitespace = self.non_whitespace or text.non_whitespace;
        }
        self.part_bag.reset(.part);
        self.in_part = true;
        return .{
            .tag = .part,
            .kind = self.kind,
            .ordinal = self.ordinal,
            .start = self.base + range.start,
            .length = range.length,
            .decoded_length = text.length,
            .content_digest = text.digest,
            .part_kind = @fromBackingInt(@backingInt(part_kind)),
            .part_array = @fromBackingInt(@backingInt(array)),
        };
    }

    fn field(self: *const ItemRecords, tag: output_format.OutputRecordTag, range: codec_abi.Range) output_format.OutputMetadataRecord {
        const decoded = Decoded.of(self.data, range, null, null);
        return .{ .tag = tag, .kind = self.kind, .ordinal = self.ordinal, .start = self.base + range.start, .length = range.length, .decoded_length = decoded.length, .content_digest = decoded.digest };
    }
};

test "an item closes into its records: members in order, the item bag, then what its kind adds" {
    const Tag = output_format.OutputRecordTag;
    const many_queries = comptime blk: {
        var text: []const u8 = "\"q\"";
        for (0..codec_abi.max_hosted_targets) |_| text = text ++ ",\"q\"";
        break :blk text;
    };
    const capped_targets: [codec_abi.max_hosted_targets]Tag = @splat(.target);
    const Row = struct { item: []const u8, tags: []const Tag, text_length: u64 = 0, non_whitespace: bool = false, text: ?[]const u8 = null };
    const rows = [_]Row{
        .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"summary\":[]}", .tags = &.{ .member, .member, .member, .extras } },
        .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"ab\"},{\"type\":\"summary_text\",\"text\":\"c\"}]}", .tags = &.{ .member, .member, .part, .extras, .part, .extras, .extras } },
        .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}", .tags = &.{ .member, .part, .extras, .extras, .text }, .text_length = 2, .non_whitespace = true, .text = "ok" },
        .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\" \"}]}", .tags = &.{ .member, .part, .extras, .extras, .text }, .text_length = 1, .text = " " },
        .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"x\":1,\"content\":[{\"type\":\"output_text\",\"text\":\"o\",\"annotations\":[]},{\"type\":\"refusal\",\"refusal\":\"no\"}]}", .tags = &.{ .member, .member, .part, .member, .extras, .part, .extras, .extras, .text }, .text_length = 3, .non_whitespace = true, .text = "ono" },
        .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\"}", .tags = &.{ .member, .extras, .name, .call_id, .arguments } },
        .{ .item = "{\"type\":\"web_search_call\",\"id\":\"ws\",\"status\":\"completed\",\"action\":{\"type\":\"search\",\"query\":\"q\",\"queries\":[\"q\",\"r\"]}}", .tags = &.{ .member, .member, .member, .extras, .action, .target, .target } },
        .{ .item = "{\"type\":\"web_search_call\",\"id\":\"ws\",\"status\":\"failed\",\"action\":{\"type\":\"find_in_page\",\"url\":\"u\",\"pattern\":\"p\"},\"encrypted_content\":null}", .tags = &.{ .member, .member, .member, .member, .extras, .action, .target, .pattern } },
        .{ .item = "{\"type\":\"web_search_call\",\"id\":\"ws\",\"status\":\"completed\",\"action\":{\"type\":\"search\",\"query\":\"q\",\"queries\":[" ++ many_queries ++ "]}}", .tags = &([_]Tag{ .member, .member, .member, .extras, .action } ++ capped_targets) },
    };
    var grammar: Grammar = undefined;
    grammar.codec = pinned;
    grammar.base = 100;
    for (rows, 0..) |row, at| {
        errdefer std.debug.print("row {d}\n", .{at});
        const data = try std.mem.concat(std.testing.allocator, u8, &.{ testing_item_event, row.item, "}" });
        defer std.testing.allocator.free(data);
        var stream: codecs.Stream = undefined;
        codecs.begin(&stream, pinned, .assistant_response);
        const answer = codecs.interpretEvent(&stream, &testing_interpret.scratch, data);
        var records: ItemRecords = .start(&grammar, data, &answer.what.item, 4);
        var tags: [80]Tag = undefined;
        var count: usize = 0;
        while (try records.next()) |record| {
            try std.testing.expectEqual(@as(u64, 4), record.ordinal);
            try std.testing.expect(record.length == 0 or record.start >= 100);
            tags[count] = record.tag;
            count += 1;
        }
        try std.testing.expectEqualSlices(Tag, row.tags, tags[0..count]);
        try std.testing.expectEqual(row.text_length, records.text_length);
        try std.testing.expectEqual(row.non_whitespace, records.non_whitespace);
        if (row.text) |text| try std.testing.expectEqualSlices(u8, &protocol.contentDigest(text), &records.text_digest);
        try std.testing.expectEqual(null, try records.next());
    }
}

const Pending = struct {
    const limit = 64;
    const Identity = struct {
        kind: codec_abi.OutputKind,
        id_digest: [32]u8,

        fn of(data: []const u8, item: anytype, index: u64) Identity {
            return .{ .kind = item.kind, .id_digest = itemIdentity(data, item.id, index) };
        }

        fn check(self: Identity, other: Identity) !void {
            if (!std.meta.eql(self, other)) return error.ContradictoryProviderOutput;
        }
    };
    const Finish = struct { data: []const u8, base: u64, location: Rejection, item: codec_abi.OutputItem };
    const State = union(enum) { added: Identity, done: Finish };
    const Slot = struct { index: u64, state: State };

    slots: [limit]Slot = undefined,
    len: usize = 0,

    fn find(self: *const Pending, index: u64) ?usize {
        for (self.slots[0..self.len], 0..) |slot, at| if (slot.index == index) return at;
        return null;
    }

    fn add(self: *Pending, index: u64, state: State) !void {
        if (self.len == limit) return error.InvalidProviderIndex;
        self.slots[self.len] = .{ .index = index, .state = state };
        self.len += 1;
    }

    fn take(self: *Pending, at: usize) State {
        const state = self.slots[at].state;
        self.len -= 1;
        self.slots[at] = self.slots[self.len];
        return state;
    }

    fn announced(self: *const Pending, index: u64, identity: Identity) bool {
        const at = self.find(index) orelse return false;
        const state = &self.slots[at].state;
        return state.* == .added and std.meta.eql(state.added, identity);
    }

    fn announce(self: *Pending, index: u64, identity: Identity) !void {
        const at = self.find(index) orelse return self.add(index, .{ .added = identity });
        const state = &self.slots[at].state;
        if (state.* == .added) try state.added.check(identity);
    }

    fn finish(self: *Pending, next: u64, index: u64, done: *const Finish) !bool {
        if (index < next) return error.ContradictoryProviderOutput;
        if (self.find(index)) |at| {
            const state = self.take(at);
            if (state != .added) return error.ContradictoryProviderOutput;
            try state.added.check(.of(done.data, &done.item, index));
        }
        if (index == next) return true;
        try self.add(index, .{ .done = done.* });
        return false;
    }

    fn ready(self: *Pending, next: u64) ?Finish {
        const at = self.find(next) orelse return null;
        if (self.slots[at].state == .added) return null;
        return self.take(at).done;
    }

    fn checkEnding(self: *const Pending, next: u64, ending: codec_abi.Ending) !void {
        for (self.slots[0..self.len]) |slot| {
            if (slot.state == .done) return error.ContradictoryProviderOutput;
            if (ending == .length_limit and slot.index >= next + self.len) return error.ContradictoryProviderOutput;
        }
        if (ending == .whole and self.len != 0) return error.UnfinishedProviderOutputItem;
    }
};

const Grammar = struct {
    codec: protocol.Codec,
    metadata: *output_format.OutputMetadataWriter,
    operation: output_format.ModelOperationKind,
    rejection: *Rejection,
    provider_failure: *ProviderFailure,
    item_count: u64,
    transcript: Transcript,
    call_count: u64,
    anchor: ?u64,
    returned_effort: ?codec_abi.ReplayEffort,
    answer: AnswerSelection,
    ending: codec_abi.Ending,
    evidence: *Evidence,
    pending: Pending,
    base: u64,
    bag: Bag,
    part_bag: Bag,
    text_hash: Sha256,

    fn begin(self: *Grammar, codec: protocol.Codec, metadata: *output_format.OutputMetadataWriter, operation: output_format.ModelOperationKind, rejection: *Rejection, provider_failure: *ProviderFailure, evidence: *Evidence) void {
        self.codec = codec;
        self.metadata = metadata;
        self.operation = operation;
        self.rejection = rejection;
        self.provider_failure = provider_failure;
        self.item_count = 0;
        self.transcript = .{};
        self.call_count = 0;
        self.anchor = null;
        self.returned_effort = null;
        self.answer = .{ .digest = protocol.contentDigest("") };
        self.ending = .whole;
        self.evidence = evidence;
        self.pending = .{};
        self.base = 0;
    }

    const Reference = enum { referenced, unreferenced };

    fn event(self: *Grammar, stream: *codecs.Stream, scratch: *codecs.InterpretScratch, data: []const u8, base: u64, raw_start: u64) !Reference {
        self.base = base;
        const answer = codecs.interpretEvent(stream, scratch, data);
        if (answer.at.stage != .stream) self.rejection.* = .{ .stage = answer.at.stage, .byte_offset = raw_start, .output_index = answer.at.output_index };
        switch (answer.what) {
            .other, .done_marker => return .unreferenced,
            .added => |added| {
                if (added.kind == .configuration_update and self.operation != .compaction) return error.UnsupportedProviderOutput;
                const index = answer.at.output_index.?;
                if (index >= self.transcript.count) try self.pending.announce(index, .of(data, added, index));
                return .unreferenced;
            },
            .item => |*item| {
                if (answer.at.output_index) |index| {
                    if (!try self.pending.finish(self.transcript.count, index, &.{ .data = data, .base = self.base, .location = self.rejection.*, .item = item.* })) return .referenced;
                }
                try self.closeItem(data, item);
                while (self.pending.ready(self.transcript.count)) |*done| {
                    self.base = done.base;
                    self.rejection.* = done.location;
                    try self.closeItem(done.data, &done.item);
                }
            },
            .completed => |*completed| try self.complete(data, completed),
            .failed => |*failed| return self.fail(data, failed),
        }
        return .referenced;
    }

    fn supersede(self: *Grammar) !void {
        std.debug.assert(self.call_count == 0 and self.item_count != 0);
        try self.metadata.discard();
        self.item_count = 0;
        self.answer = .{ .digest = protocol.contentDigest("") };
    }

    noinline fn closeItem(self: *Grammar, data: []const u8, item: *const codec_abi.OutputItem) !void {
        const kind = outputKind(item.kind);
        if (kind == .compaction and self.operation == .compaction and self.anchor != null) try self.supersede();
        const ordinal = self.item_count;
        var records: ItemRecords = .start(self, data, item, ordinal);
        const id_digest = itemIdentity(data, item.id, self.transcript.count);
        try self.transcript.recordItem(&records, id_digest, self.metadata);
        switch (kind) {
            .compaction => {
                self.anchor = ordinal;
                self.returned_effort = null;
            },
            .configuration_update => {
                if (self.anchor == null or ordinal != self.anchor.? + 1) return error.UnsupportedProviderOutput;
                self.returned_effort = item.returned_effort;
            },
            .message => self.answer.accept(&.{ .ordinal = ordinal, .phase = item.answer_phase, .length = records.text_length, .digest = records.text_digest, .non_whitespace = records.non_whitespace }),
            .function_call => self.call_count += 1,
            .reasoning, .web_search_call, .reasoning_deadline, .current_time_reminder, .clock_call, .clock_call_output => {},
        }
        const record: output_format.OutputMetadataRecord = .{
            .tag = .item,
            .kind = kind,
            .ordinal = ordinal,
            .start = self.base + item.whole.start,
            .length = item.whole.length,
            .id_digest = id_digest,
            .content_digest = digestOf(data, item.whole),
            .omit_reasoning_text = item.omit_reasoning_text,
            .phase = @fromBackingInt(@backingInt(item.phase)),
        };
        try self.metadata.append(&record);
        self.item_count += 1;
    }

    noinline fn complete(self: *Grammar, data: []const u8, completed: *const codec_abi.Completed) !void {
        try self.pending.checkEnding(self.transcript.count, completed.ending);
        self.ending = completed.ending;
        if (self.ending == .length_limit and (self.operation == .compaction or self.call_count == 0)) return error.ProviderOutputLimit;
        if (self.item_count == 0) return error.MissingProviderOutputItems;
        if (self.answer.finals > 1) return error.MultipleFinalAnswers;
        switch (self.operation) {
            .assistant_response => if (self.answer.ordinal == null and self.call_count == 0) return error.MissingAssistantAnswer,
            .compaction => if (self.anchor == null) return error.MissingCompactionItem,
        }
        if (completed.check) |reason| return reasonError(reason);
        _ = Decoded.of(data, completed.response_id, null, &self.evidence.response_id);
        if (completed.served_model) |model| _ = Decoded.of(data, model, null, &self.evidence.served_model);
        const metadata = self.metadata;
        var transcript: Transcript = .{};
        var dropped: u64 = 0;
        var cursor = completed.output;
        while (codecs.nextMember(self.codec, data, &cursor)) |member| switch (member) {
            .terminal => |*terminal| {
                const identity = Pending.Identity.of(data, terminal, transcript.count + dropped);
                if (self.ending == .length_limit and transcript.count == self.transcript.count) {
                    if (!self.pending.announced(self.transcript.count + dropped, identity)) return error.ContradictoryProviderOutput;
                    dropped += 1;
                    continue;
                }
                if (try terminal.decoded) |*item| {
                    var records: ItemRecords = .start(self, data, item, transcript.count);
                    try transcript.recordItem(&records, identity.id_digest, null);
                } else transcript.item(outputKind(identity.kind), identity.id_digest, .unphased, false);
            },
            .terminal_failed => |reason| return reasonError(reason),
            .bag, .part, .part_end => unreachable,
        };
        if (transcript.count != 0 and !self.transcript.agrees(&transcript)) return error.ContradictoryProviderOutput;
        switch (completed.usage) {
            .absent => {},
            .failed => |reason| return reasonError(reason),
            .report => |report| try metadata.append(&.{
                .tag = .usage,
                .start = self.base + report.whole.start,
                .length = report.whole.length,
                .content_digest = digestOf(data, report.whole),
                .usage = if (report.counts) |usage| .{ .uncached = usage.uncached, .cache_read = usage.cache_read, .cache_write = usage.cache_write, .output = usage.output } else null,
            }),
        }
        try metadata.sealForRead();
    }

    noinline fn fail(self: *Grammar, data: []const u8, failed: *const codec_abi.Failed) anyerror {
        if (failed.report.code != null or failed.report.message != null) readReport(&self.provider_failure.report, data, failed.report);
        if (failed.reason != .reported_provider_failure) return reasonError(failed.reason);
        self.provider_failure.refusal = failed.refusal;
        self.provider_failure.resets_at = failed.resets_at;
        return if (self.provider_failure.refusal != null) error.PermanentProviderFailure else error.TemporaryProviderFailure;
    }

    fn outputKind(kind: codec_abi.OutputKind) output_format.OutputItemKind {
        return @fromBackingInt(@backingInt(kind));
    }
};

const reasonError = codec_abi.reasonError;

const pinned: protocol.Codec = .@"openai-responses/1";

var testing_decode: Decode = undefined;

const Classified = struct { response: execution.ErrorResponse, failure: ProviderFailure };

fn classifyForTesting(tmp: *std.testing.TmpDir, codec: protocol.Codec, body: []const u8, length: u64, status: u16, out: *Classified) !void {
    const file = try tmp.dir.createFile(std.testing.io, "error-body", .{ .read = true, .truncate = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, body);
    out.response = classify(&testing_decode, codec, null, std.testing.io, file, length, status, &.{}, &out.failure);
}

fn repeat(comptime text: []const u8, comptime count: usize) []const u8 {
    comptime var out: []const u8 = "";
    inline for (0..count) |_| out = out ++ text;
    return out;
}

test "an HTTP error body keeps its refusal and the provider's own words" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { body: []const u8, status: u16, refusal: ?transport_policy.Refusal, report: []const u8, cut: [2]bool = .{ false, false } }{
        .{ .body = "{\"error\":{\"message\":\"The model `gpt-x` does not exist.\",\"type\":\"invalid_request_error\",\"param\":null,\"code\":\"model_not_found\"}}", .status = 404, .refusal = .model_unavailable, .report = "model_not_found: The model `gpt-x` does not exist." },
        .{ .body = "{\"error\":{\"message\":\"Unsupported parameter.\",\"type\":\"invalid_request_error\",\"code\":null}}", .status = 400, .refusal = null, .report = "invalid_request_error: Unsupported parameter." },
        .{ .body = "{\"detail\":\"Unsupported model\"}", .status = 400, .refusal = null, .report = "Unsupported model" },
        .{ .body = "{\"error\":{\"code\":\"cyber_policy\",\"co\\u0064e\":\"x\"}}", .status = 403, .refusal = null, .report = "" },
        .{ .body = "{\"error\":{\"code\":\"cyber_policy\"},\"late\":[1,]}", .status = 403, .refusal = null, .report = "" },
        .{ .body = "not json", .status = 502, .refusal = null, .report = "" },
        .{ .body = "{\"error\":{\"code\":\"cyber_policy\"}}", .status = 200, .refusal = null, .report = "" },
        .{ .body = "{\"error\":{\"code\":\"" ++ comptime repeat("c", 300) ++ "\",\"message\":\"m\"}}", .status = 400, .refusal = null, .report = comptime repeat("c", 256) ++ "…: m", .cut = .{ true, false } },
    };
    var classified: Classified = undefined;
    for (cases) |case| {
        try classifyForTesting(&tmp, pinned, case.body, case.body.len, case.status, &classified);
        try std.testing.expectEqual(case.refusal, classified.failure.refusal);
        if (case.refusal) |refusal| try std.testing.expectEqual(execution.ErrorResponse{ .refusal = refusal }, classified.response);
        try expectReport(case.report, &classified.failure.report);
        try expectCuts(case.cut, &classified.failure.report);
    }
    const ordered = [_]struct { body: []const u8, status: u16, kind: std.meta.Tag(execution.ErrorResponse), report: []const u8 }{
        .{ .body = "{\"error\":{\"code\":\"insufficient_quota\",\"message\":\"Out.\"}}", .status = 429, .kind = .quota, .report = "insufficient_quota: Out." },
        .{ .body = "{\"error\":{\"code\":\"insufficient_quota\",\"message\":\"Out.\"}}", .status = 403, .kind = .refusal, .report = "insufficient_quota: Out." },
        .{ .body = "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Too long.\"}}", .status = 400, .kind = .context_overflow, .report = "context_length_exceeded: Too long." },
        .{ .body = "{\"error\":{\"type\":\"insufficient_quota\",\"message\":\"Out.\"}}", .status = 403, .kind = .refusal, .report = "insufficient_quota: Out." },
        .{ .body = "{\"error\":{\"type\":\"model_not_found\"}}", .status = 503, .kind = .refusal, .report = "model_not_found" },
        .{ .body = "{\"error\":{\"type\":\"context_length_exceeded\",\"message\":\"Too long.\"}}", .status = 400, .kind = .context_overflow, .report = "context_length_exceeded: Too long." },
        .{ .body = "{\"error\":{\"code\":\"rate_limit_exceeded\"}}", .status = 429, .kind = .ordinary, .report = "rate_limit_exceeded" },
    };
    for (ordered) |case| {
        try classifyForTesting(&tmp, pinned, case.body, case.body.len, case.status, &classified);
        try std.testing.expectEqual(case.kind, std.meta.activeTag(classified.response));
        try expectReport(case.report, &classified.failure.report);
    }
}

test "context overflow requires exact valid provider code over HTTP" {
    const cases = .{
        .{ "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"too long\"}}", true },
        .{ "{\"error\":{\"code\":\"context_length_exceeded_extra\"}}", false },
        .{ "{\"error\":{\"message\":\"context_length_exceeded\"}}", false },
        .{ "{\"error\":{\"code\":\"context_length_exceeded\"},\"late\":[1,]}", false },
        .{ "{\"error\":{\"code\":\"context_length_exceeded\",\"code\":\"other\"}}", false },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var classified: Classified = undefined;
    inline for (cases) |case| {
        try classifyForTesting(&tmp, pinned, case[0], case[0].len, 400, &classified);
        try std.testing.expectEqual(case[1], classified.response == .context_overflow);
        try classifyForTesting(&tmp, pinned, case[0], case[0].len, 200, &classified);
        try std.testing.expect(classified.response != .context_overflow);
    }
    try classifyForTesting(&tmp, pinned, "{}", 3, 503, &classified);
    try std.testing.expectEqual(execution.ErrorResponse{ .unreadable = error.ShortSealedRead }, classified.response);
}

test "a malformed number makes a body not JSON, which narrows nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_]struct { body: []const u8, status: u16 }{
        .{ .body = "{\"error\":{\"code\":\"context_length_exceeded\",\"param\":1.2.3}}", .status = 400 },
        .{ .body = "{\"error\":{\"code\":\"insufficient_quota\",\"n\":0.1.1}}", .status = 429 },
        .{ .body = "{\"error\":{\"code\":\"cyber_policy\",\"x\":1.2.3}}", .status = 403 },
    };
    var classified: Classified = undefined;
    for (cases) |case| {
        try classifyForTesting(&tmp, pinned, case.body, case.body.len, case.status, &classified);
        try std.testing.expectEqual(execution.ErrorResponse.ordinary, classified.response);
        try std.testing.expectEqual(@as(?transport_policy.Refusal, null), classified.failure.refusal);
        try std.testing.expect(classified.failure.report.isEmpty());
        const disposition: transport_policy.Disposition = if (case.status == 429) .temporary_http else .permanent_http;
        const failure = execution.transferDecision(.{ .transport_finished = .{ .disposition = disposition, .http_status = case.status, .retry_after_ms = 9_000 } }, classified.response, null).fail;
        try std.testing.expectEqual(if (case.status == 429) execution.FailureKind.temporary else .permanent, failure.kind);
        try std.testing.expect(failure.quota == null);
    }
}

test "a large error body classifies as its small twin does" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const small = "{\"error\":{\"code\":\"usage_limit_reached\",\"resets_at\":1800000123,\"message\":\"Out.\"}}";
    var expected: Classified = undefined;
    try classifyForTesting(&tmp, pinned, small, small.len, 429, &expected);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    try body.appendSlice(std.testing.allocator, "{\"error\":{\"message\":\"Out.\",\"padding\":[");
    for (0..64 * 1024) |index| try body.print(std.testing.allocator, "{s}\"pad\\u0041{d}\"", .{ if (index == 0) "" else ",", index % 10 });
    try body.appendSlice(std.testing.allocator, "],\"resets_at\":1800000123,\"code\":\"usage_limit_reached\"},\"more\":{\"code\":\"cyber_policy\"}}");
    try std.testing.expect(body.items.len > 850_000);
    var large: Classified = undefined;
    try classifyForTesting(&tmp, pinned, body.items, body.items.len, 429, &large);
    try std.testing.expectEqual(expected.response, large.response);
    try std.testing.expectEqual(expected.failure.refusal, large.failure.refusal);
    try std.testing.expectEqualDeep(expected.failure.report, large.failure.report);
}

var testing_interpret: Interpret = undefined;
var testing_provider_failure: ProviderFailure = undefined;

pub fn testingInterpret() *Interpret {
    comptime std.debug.assert(@import("builtin").is_test);
    return &testing_interpret;
}

pub fn testingProviderFailure() *ProviderFailure {
    comptime std.debug.assert(@import("builtin").is_test);
    return &testing_provider_failure;
}

fn expectReport(expected: []const u8, report: *const failure_report.Report) !void {
    var out: [outcome_code.max_report_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(expected, report.joined(&out));
}

fn expectCuts(expected: [2]bool, report: *const failure_report.Report) !void {
    try std.testing.expectEqual(expected, [2]bool{ report.code.cut, report.message.cut });
}

const testing_item_event = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":";

pub fn recordItemForTesting(metadata: *output_format.OutputMetadataWriter, source: std.Io.File, start: u64, length: u64, ordinal: u64, operation: output_format.ModelOperationKind) !output_format.OutputMetadataRecord {
    comptime std.debug.assert(@import("builtin").is_test);
    const io = metadata.io;
    const bytes = try pages.mapReadOnly(io, source, start + length);
    defer pages.unmapReadOnly(bytes);
    const data = try std.mem.concat(std.testing.allocator, u8, &.{ testing_item_event, bytes[@intCast(start)..], "}" });
    defer std.testing.allocator.free(data);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "item-records", .{ .read = true });
    defer file.close(io);
    var used: std.atomic.Value(u64) = .init(0);
    var records: output_format.OutputMetadataWriter = .{ .io = io, .file = file, .budget = .{ .used = &used, .limit = std.math.maxInt(u64) } };
    var rejection: Rejection = .{};
    const grammar = &testing_interpret.grammar;
    var evidence: Evidence = .{ .response_id = .{ .len = 0 }, .served_model = .{ .len = 0 } };
    grammar.begin(pinned, &records, operation, &rejection, testingProviderFailure(), &evidence);
    grammar.item_count = ordinal;
    var stream: codecs.Stream = undefined;
    codecs.begin(&stream, pinned, switch (operation) {
        .assistant_response => .assistant_response,
        .compaction => .compaction,
    });
    _ = try grammar.event(&stream, &testing_interpret.scratch, data, 0, 0);
    if (grammar.item_count != ordinal + 1) return error.TestUnexpectedResult;
    var reader = try output_format.OutputMetadataReader.init(io, file);
    while (try reader.next()) |record| {
        var moved = record;
        switch (record.tag) {
            .member, .part, .name, .call_id, .arguments, .item, .pattern, .target => moved.start = record.start - testing_item_event.len + start,
            else => {},
        }
        try metadata.append(&moved);
        if (record.tag == .item) return moved;
    }
    unreachable;
}

pub fn readUsageForTesting(io: std.Io, file: std.Io.File, start: u64, length: u64) !?output_format.Usage {
    comptime std.debug.assert(@import("builtin").is_test);
    const bytes = try pages.mapReadOnly(io, file, start + length);
    defer pages.unmapReadOnly(bytes);
    const data = try std.mem.concat(std.testing.allocator, u8, &.{ "{\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[],\"usage\":", bytes[@intCast(start)..], "}}" });
    defer std.testing.allocator.free(data);
    var stream: codecs.Stream = undefined;
    codecs.begin(&stream, pinned, .assistant_response);
    const answer = codecs.interpretEvent(&stream, &testing_interpret.scratch, data);
    return switch (answer.what) {
        .completed => |completed| switch (completed.usage) {
            .absent => null,
            .failed => |reason| reasonError(reason),
            .report => |report| if (report.counts) |usage| .{ .uncached = usage.uncached, .cache_read = usage.cache_read, .cache_write = usage.cache_write, .output = usage.output } else null,
        },
        .failed => |failed| reasonError(failed.reason),
        else => error.TestUnexpectedResult,
    };
}

var testing_interpretation: Interpretation = undefined;

fn validate(source: std.Io.File, source_length: u64, metadata: *output_format.OutputMetadataWriter, event_data: *EventData, codec: protocol.Codec, operation: output_format.ModelOperationKind) anyerror!Validated {
    interpret(&testing_interpret, codec, std.testing.io, source, source_length, metadata, event_data, operation, .{}, testingProviderFailure(), &testing_interpretation);
    return switch (testing_interpretation) {
        .accepted => |*accepted| accepted.output,
        .rejected => |*rejected| rejected.reason,
    };
}

fn testingObject(tmp: *std.testing.TmpDir, bytes: []const u8) !struct { file: std.Io.File } {
    const file = try tmp.dir.createFile(std.testing.io, "object", .{ .read = true });
    errdefer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, bytes);
    return .{ .file = file };
}

const replay_cases = [_]struct { item: []const u8, operation: output_format.ModelOperationKind = .assistant_response, omits_reasoning_text: bool = false, import: ?anyerror = null }{
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"future\":{\"nested\":[null,true]}}" },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\"}" },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":null}" },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"summary\":null}", .import = error.UnexpectedJsonDelimiter },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"not reasoning\"}]}", .import = error.UnsupportedReasoningBlock },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"summary\":[{\"type\":\"refusal\",\"refusal\":\"not a summary\"}]}", .import = error.UnsupportedReasoningBlock },
    .{ .item = "{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"opaque\",\"created_by\":\"canonical\"}", .operation = .compaction },
    .{ .item = "{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"\"}", .operation = .compaction, .import = error.ContinuationUnavailable },
    .{ .item = "{\"type\":\"web_search_call\",\"id\":\"ws\",\"status\":\"completed\",\"action\":{\"type\":\"search\",\"query\":\"q\",\"queries\":[\"q\"]}}" },
    .{ .item = "{\"type\":\"web_search_call\",\"id\":\"ws\",\"status\":\"failed\",\"action\":{\"type\":\"find_in_page\",\"url\":\"u\",\"pattern\":\"p\"},\"encrypted_content\":null}" },
    .{ .item = "{\"type\":\"web_search_call\",\"id\":\"ws\",\"action\":{\"type\":\"future\"}}" },
    .{ .item = "{\"type\":\"web_search_call\",\"id\":\"ws\",\"status\":\"searching\"}", .import = error.UnsupportedItemStatus },
    .{ .item = "{\"type\":\"web_search_call\",\"id\":\"ws\",\"encrypted_content\":7}", .import = error.ExpectedJsonString },
    .{ .item = "{\"type\":\"web_search_call\",\"id\":\"\"}", .import = error.EmptyProviderIdentity },
    .{ .item = "{\"type\":\"web_search_call\",\"id\":\"ws\",\"status\":\"completed\"}", .operation = .compaction, .import = error.UnsupportedProviderOutput },
    .{ .item = "{\"type\":\"reasoning_deadline\",\"id\":\"rd\",\"deadline\":\"2026-12-13T01:41:46.637600058Z\",\"reason\":\"activated\"}" },
    .{ .item = "{\"type\":\"current_time_reminder\",\"id\":\"ctr\",\"current_time\":\"2026-12-12T01:41:46.752490911Z\"}" },
    .{ .item = "{\"type\":\"clock_call\",\"id\":\"cc\",\"call_id\":\"call\"}" },
    .{ .item = "{\"type\":\"clock_call_output\",\"id\":\"cco\",\"call_id\":\"call\",\"output\":\"2026-12-12T01:41:47.84991537Z\"}" },
    .{ .item = "{\"type\":\"reasoning_deadline\",\"id\":\"rd\",\"status\":\"completed\",\"reason\":{\"future\":[1]},\"reason\":7}" },
    .{ .item = "{\"type\":\"clock_call_output\",\"id\":\"cco\",\"call_id\":\"call\",\"output\":null,\"output\":\"a\"}" },
    .{ .item = "{\"type\":\"current_time_reminder\",\"id\":\"ctr\",\"status\":\"in_progress\",\"current_time\":\"t\"}", .import = error.UnsupportedItemStatus },
    .{ .item = "{\"type\":\"clock_call\",\"id\":\"cc\",\"status\":null,\"call_id\":\"call\"}", .import = error.ExpectedJsonString },
    .{ .item = "{\"type\":\"clock_call\",\"id\":\"\",\"call_id\":\"call\"}", .import = error.EmptyProviderIdentity },
    .{ .item = "{\"type\":\"clock_call_output\",\"call_id\":\"call\",\"output\":\"t\"}", .import = error.MissingProviderField },
    .{ .item = "{\"type\":\"reasoning_deadline\",\"id\":\"rd\",\"internal_chat_message_metadata_passthrough\":{\"cell_id\":null}}", .import = error.UnsupportedMetadataAuthority },
    .{ .item = "{\"type\":\"compaction_v2\",\"id\":\"c\",\"encrypted_content\":\"opaque\"}", .import = error.UnsupportedItemType },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}" },
    .{ .item = "{\"id\":\"msg_partial\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"First result.\"}],\"phase\":\"partial_answer\"}" },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"phase\":\"partial_answers\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}", .import = error.UnsupportedMessagePhase },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"future_text\",\"text\":\"ok\"}]}", .import = error.UnsupportedContentBlock },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"call\",\"arguments\":\"{}\",\"caller\":{\"type\":\"future\"}}", .import = error.UnsupportedCaller },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"call\",\"arguments\":\"{}\",\"async\":17}", .import = error.InvalidJsonLiteral },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"status\":\"in_progress\",\"encrypted_content\":\"opaque\"}", .import = error.UnsupportedItemStatus },
    .{ .item = "{\"content\":[{\"text\":\"ok\",\"annotations\":[{\"url\":\"https://example.com\",\"type\":\"url_citation\"}],\"type\":\"output_text\"}],\"role\":\"assistant\",\"phase\":\"final_answer\",\"id\":\"m\",\"type\":\"message\"}" },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\",\"annotations\":[{\"type\":\"file_citation\"}]}]}", .import = error.UnsupportedAnnotation },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[]}", .import = error.MalformedProviderOutput },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"user\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}", .import = error.UnsupportedMessageRole },
    .{ .item = "{\"summary\":[{\"annotations\":false,\"text\":\"summary\",\"type\":\"summary_text\"}],\"content\":[{\"text\":\"private\",\"type\":\"reasoning_text\"}],\"encrypted_content\":\"opaque\",\"id\":\"r\",\"type\":\"reasoning\"}", .omits_reasoning_text = true },
    .{ .item = "{\"content\":[{\"type\":\"reasoning_text\",\"text\":\"private\",\"annotations\":[],\"annotations\":false}],\"encrypted_content\":\"opaque\",\"id\":\"r\",\"type\":\"reasoning\"}", .omits_reasoning_text = true },
    .{ .item = "{\"summary\":[{\"type\":\"summary_text\",\"text\":\"summary\",\"annotations\":[{\"type\":\"future\",\"type\":false}]}],\"encrypted_content\":\"opaque\",\"id\":\"r\",\"type\":\"reasoning\"}" },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"text\":null}", .import = error.UnsupportedReasoningText },
    .{ .item = "{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"opaque\",\"internal_chat_message_metadata_passthrough\":{\"cell_id\":null}}", .operation = .compaction, .import = error.UnsupportedMetadataAuthority },
    .{ .item = "{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"opaque\",\"internal_chat_message_metadata_passthrough\":{\"future\":{\"cell_id\":null}}}", .operation = .compaction },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"\",\"caller\":null,\"async\":null,\"namespace\":\"\",\"encrypted_function_args\":null}" },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\",\"async\":true}", .import = error.UnsupportedAsyncCall },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\",\"namespace\":\"program\"}", .import = error.UnsupportedCallControl },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\",\"encrypted_function_args\":\"opaque\"}", .import = error.UnsupportedCallControl },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"summary\":[{\"type\":\"output_text\",\"text\":\"a\",\"text\":\"b\"}]}", .import = error.UnsupportedReasoningBlock },
};

test "the item grammar rejects unsupported meaning and preserves open fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ replay_cases, agreement_cases }) |cases| for (cases) |case| {
        if (importTestingItem(&tmp, case.item, case.operation)) |imported| {
            try std.testing.expectEqual(@as(?anyerror, null), case.import);
            try std.testing.expectEqual(case.omits_reasoning_text, imported.first_item.omit_reasoning_text);
        } else |err| try std.testing.expectEqual(case.import, @as(?anyerror, err));
    };
}

const replay_failure_cases = [_]struct { item: []const u8, operation: output_format.ModelOperationKind = .assistant_response, import: anyerror }{
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"id\":\"s\",\"encrypted_content\":\"opaque\"}", .import = error.DuplicateJsonField },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\",\"text\":\"other\"}]}", .import = error.DuplicateJsonField },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\",\"annotations\":[{\"type\":\"url_citation\",\"type\":\"url_citation\"}]}]}", .import = error.DuplicateJsonField },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"status\":\"future\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\",\"annotations\":[{\"type\":\"future\",\"type\":false}]}]}", .import = error.UnsupportedItemStatus },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"content\":[{\"type\":\"future_text\"},{\"type\":\"reasoning_text\",\"text\":\"a\",\"text\":\"b\"}]}", .import = error.UnsupportedReasoningBlock },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"content\":[{\"type\":\"reasoning_text\",\"text\":\"a\",\"text\":\"b\"},{\"type\":\"future_text\"}]}", .import = error.DuplicateJsonField },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"summary\":[{\"type\":\"future_text\"},{\"type\":\"summary_text\",\"text\":\"a\",\"text\":\"b\"}]}", .import = error.UnsupportedReasoningBlock },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"a\",\"text\":\"b\"},{\"type\":\"future_text\"}]}", .import = error.DuplicateJsonField },
    .{ .item = "{\"type\":\"future\",\"id\":\"r\",\"open\":[true,]}", .import = error.InvalidJsonValue },
    .{ .item = "{\"type\":\"clock_call\",\"id\":\"a\",\"id\":\"b\",\"call_id\":\"call\"}", .import = error.DuplicateJsonField },
    .{ .item = "{\"type\":\"reasoning_deadline\",\"id\":\"rd\",\"status\":\"completed\",\"status\":\"completed\"}", .import = error.DuplicateJsonField },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"future\":\"\xff\"}", .import = error.InvalidJsonUtf8 },
};

test "the item grammar refuses consumed duplicates and syntax" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (replay_failure_cases) |case| try std.testing.expectError(case.import, importTestingItem(&tmp, case.item, case.operation));
}

fn importTestingItem(tmp: *std.testing.TmpDir, item: []const u8, operation: output_format.ModelOperationKind) !TestingValidation {
    const trailer = "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"id\":\"t\",\"name\":\"bash\",\"call_id\":\"t\",\"arguments\":\"{}\"}}\n\n";
    const sse = try std.testing.allocator.print(
        "data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}\n\n{s}" ++
            "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}}}\n\n",
        .{ item, if (operation == .compaction) "" else trailer },
    );
    defer std.testing.allocator.free(sse);
    return validateTestingOperation(tmp, sse, 64 * 1024, operation);
}

const long_type_item = "{\"type\":\"" ++ @as([max_evidence_bytes + 1]u8, @splat('m')) ++ "\",\"id\":\"m\"}";

const agreement_cases = [_]struct { item: []const u8, operation: output_format.ModelOperationKind = .assistant_response, omits_reasoning_text: bool = false, import: ?anyerror = null }{
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\",\"content\":1,\"content\":2}" },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"content\":[{\"type\":\"reasoning_text\",\"text\":\"private\"}]}", .omits_reasoning_text = true },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\",\"caller\":\"direct\"}", .import = error.UnexpectedJsonDelimiter },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\",\"caller\":{}}", .import = error.UnsupportedCaller },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\",\"caller\":{\"type\":7}}", .import = error.ExpectedJsonString },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\",\"async\":\"false\"}", .import = error.InvalidJsonLiteral },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\",\"namespace\":17}", .import = error.ExpectedJsonString },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"\",\"call_id\":\"c\",\"arguments\":\"{}\"}", .import = error.EmptyProviderIdentity },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"arguments\":\"{}\"}", .import = error.MissingProviderField },
    .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":null}", .import = error.ExpectedJsonString },
    .{ .item = "{\"type\":\"message\",\"id\":\"\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}", .import = error.EmptyProviderIdentity },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"status\":null,\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}", .import = error.ExpectedJsonString },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"phase\":42,\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}", .import = error.ExpectedJsonString },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":{}}", .import = error.UnexpectedJsonDelimiter },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\"}", .import = error.MissingProviderField },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[\"ok\"]}", .import = error.UnexpectedJsonDelimiter },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\",\"annotations\":{}}]}", .import = error.UnexpectedJsonDelimiter },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\",\"annotations\":[{}]}]}", .import = error.MissingProviderField },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\"}]}", .import = error.MissingProviderField },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"refusal\",\"refusal\":null}]}", .import = error.ExpectedJsonString },
    .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"no\",\"text\":1,\"text\":2}]}" },
    .{ .item = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\",\"summary\":[{\"text\":\"untyped\"}]}", .import = error.MissingProviderField },
    .{ .item = "{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"opaque\",\"internal_chat_message_metadata_passthrough\":[]}", .operation = .compaction, .import = error.UnexpectedJsonDelimiter },
    .{ .item = long_type_item, .import = error.ProviderValueTooLong },
};

test "import names the first rule broken in lookup order" {
    const cases = [_]struct {
        item: []const u8,
        operation: output_format.ModelOperationKind,
        import: anyerror,
    }{
        .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"status\":\"future\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\",\"text\":\"other\"}]}", .operation = .assistant_response, .import = error.UnsupportedItemStatus },
        .{ .item = "{\"type\":\"compaction\",\"id\":\"c\",\"status\":\"future\",\"encrypted_content\":\"a\",\"encrypted_content\":\"b\"}", .operation = .compaction, .import = error.UnsupportedItemStatus },
        .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"status\":\"future\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\",\"annotations\":[],\"annotations\":false}]}", .operation = .assistant_response, .import = error.UnsupportedItemStatus },
        .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"future_text\"},{\"type\":\"output_text\",\"text\":\"a\",\"text\":\"b\"}]}", .operation = .assistant_response, .import = error.UnsupportedContentBlock },
        .{ .item = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"a\",\"text\":\"b\"},{\"type\":\"future_text\"}]}", .operation = .assistant_response, .import = error.DuplicateJsonField },
        .{ .item = "{\"type\":\"message\",\"type\":\"message\",\"id\":\"m\",\"status\":\"future\"}", .operation = .assistant_response, .import = error.DuplicateJsonField },
        .{ .item = "{\"type\":\"compaction\",\"id\":\"c\"}", .operation = .assistant_response, .import = error.UnsupportedProviderOutput },
        .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"\",\"arguments\":\"{}\"}", .operation = .compaction, .import = error.UnsupportedProviderOutput },
        .{ .item = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\",\"caller\":{\"type\":null}}", .operation = .compaction, .import = error.UnsupportedProviderOutput },
        .{ .item = "{\"type\":\"compaction\",\"id\":\"c\",\"internal_chat_message_metadata_passthrough\":{\"cell_id\":1}}", .operation = .assistant_response, .import = error.UnsupportedMetadataAuthority },
        .{ .item = "{\"type\":\"function_call\",\"id\":\"\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\"}", .operation = .compaction, .import = error.EmptyProviderIdentity },
        .{ .item = "{\"type\":\"reasoning\",\"id\":\"\",\"status\":\"future\",\"encrypted_content\":\"opaque\"}", .operation = .assistant_response, .import = error.EmptyProviderIdentity },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |case| {
        try std.testing.expectError(case.import, importTestingItem(&tmp, case.item, case.operation));
    }
}

test "long escaped strings decode and locate exactly" {
    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    var decoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer decoded.deinit();
    for (0..40) |i| {
        const run: [100]u8 = @splat(@intCast('a' + i % 26));
        try encoded.writer.writeAll(run[0 .. 60 + i]);
        try decoded.writer.writeAll(run[0 .. 60 + i]);
        switch (i % 4) {
            0 => {
                try encoded.writer.writeAll("\\\"");
                try decoded.writer.writeAll("\"");
            },
            1 => {
                try encoded.writer.writeAll("\\u00e9\\n");
                try decoded.writer.writeAll("\u{e9}\n");
            },
            2 => {
                try encoded.writer.writeAll("\u{1f680}");
                try decoded.writer.writeAll("\u{1f680}");
            },
            else => {},
        }
    }
    const text = encoded.written();
    const item = try std.testing.allocator.print(
        "{{\"future_{s}\":\"{s}\",\"arguments\" : \"{s}\",\"call_id\":\"{s}\",\"name\":\"bash\",\"id\":\"{s}\",\"type\":\"function_call\"}}",
        .{ text[0..200], text, text, text, text },
    );
    defer std.testing.allocator.free(item);
    const prefix = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":";
    const sse = try std.testing.allocator.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}\n\n" ++
        "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}}}\n\n", .{item});
    defer std.testing.allocator.free(sse);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingSse(&tmp, sse, 64 * 1024);
    try std.testing.expectEqualSlices(u8, &protocol.contentDigest(decoded.written()), &accepted.first_item.id_digest);
    var located: usize = 0;
    for (accepted.records[0..accepted.record_count]) |record| {
        const value = switch (record.tag) {
            .name => "bash",
            .call_id, .arguments => decoded.written(),
            else => continue,
        };
        try std.testing.expectEqual(value.len, record.decoded_length);
        try std.testing.expectEqualSlices(u8, &protocol.contentDigest(value), &record.content_digest);
        if (record.tag != .name) try std.testing.expectEqualStrings(text, item[@intCast(record.start - prefix.len)..][0..@intCast(record.length)]);
        located += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), located);
    _ = try importTestingItem(&tmp, item, .assistant_response);
}

const TestingValidation = struct {
    output: Validated,
    metadata_bytes: u64,
    first_item: output_format.OutputMetadataRecord,
    first_part: ?output_format.OutputMetadataRecord,
    records: [24]output_format.OutputMetadataRecord,
    record_count: usize,
    usage: ?output_format.Usage,
    item_text: [4096]u8,
    item_text_len: usize,

    fn items(self: *const TestingValidation) []const u8 {
        return self.item_text[0..self.item_text_len];
    }
};

fn validateTestingSse(tmp: *std.testing.TmpDir, bytes: []const u8, metadata_limit: u64) !TestingValidation {
    return validateTestingOperation(tmp, bytes, metadata_limit, .assistant_response);
}

fn validateTestingOperation(tmp: *std.testing.TmpDir, bytes: []const u8, metadata_limit: u64, operation: output_format.ModelOperationKind) !TestingValidation {
    return validateTestingWire(tmp, pinned, bytes, metadata_limit, operation);
}

fn validateTestingWire(tmp: *std.testing.TmpDir, codec: protocol.Codec, bytes: []const u8, metadata_limit: u64, operation: output_format.ModelOperationKind) !TestingValidation {
    const source = try tmp.dir.createFile(std.testing.io, "provider-sse", .{ .read = true });
    errdefer source.close(std.testing.io);
    try source.writeStreamingAll(std.testing.io, bytes);
    try source.sync(std.testing.io);
    var root: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root);
    var used: std.atomic.Value(u64) = .init(0);
    var retained: ?named_scratch.Owner = null;
    var metadata = try output_format.OutputMetadataWriter.init(
        std.testing.io,
        root[0..root_length],
        "provider-test-metadata",
        .{ .used = &used, .limit = metadata_limit },
        .{},
        &retained,
    );
    errdefer metadata.deinit();
    var data_used: std.atomic.Value(u64) = .init(0);
    var event_data: EventData = undefined;
    try event_data.init(std.testing.io, root[0..root_length], "provider-test-data", .{ .used = &data_used, .limit = bytes.len }, false, &retained);
    defer event_data.deinit();
    const validated = try validate(source, bytes.len, &metadata, &event_data, codec, operation);
    const metadata_bytes = used.load(.acquire);
    var reader = try output_format.OutputMetadataReader.init(std.testing.io, metadata.file);
    var result: TestingValidation = undefined;
    result.output = validated;
    result.metadata_bytes = metadata_bytes;
    result.first_part = null;
    result.record_count = 0;
    result.first_item = while (try reader.next()) |record| {
        if (result.record_count < result.records.len) {
            result.records[result.record_count] = record;
            result.record_count += 1;
        }
        if (record.tag == .item) break record;
        if (record.tag == .part and result.first_part == null) result.first_part = record;
    } else unreachable;
    result.usage = null;
    while (try reader.next()) |record| {
        if (record.tag == .usage) result.usage = record.usage;
    }
    result.item_text_len = 0;
    var items = try output_format.OutputMetadataReader.init(std.testing.io, metadata.file);
    while (try items.next()) |record| {
        if (record.tag != .item) continue;
        const length: usize = @intCast(record.length);
        const line = std.fmt.bufPrint(result.item_text[result.item_text_len..], "item {s} ", .{@tagName(record.kind)}) catch break;
        const start = result.item_text_len + line.len;
        if (start + length + 1 > result.item_text.len) break;
        if (try event_data.file.readPositionalAll(std.testing.io, result.item_text[start..][0..length], record.start) != length) return error.ShortSealedRead;
        result.item_text_len = start + length;
        result.item_text[result.item_text_len] = '\n';
        result.item_text_len += 1;
    }
    metadata.deinit();
    source.close(std.testing.io);
    return result;
}

test "a provider error event keeps its refusal and the provider's own words" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const long = comptime repeat("é", 200);
    const cases = [_]struct { event: []const u8, err: anyerror, refusal: ?transport_policy.Refusal, report: []const u8, cut: [2]bool = .{ false, false } }{
        .{ .event = "{\"type\":\"error\",\"code\":\"cyber_policy\",\"message\":\"This request has been flagged for potentially high-risk cyber activity.\",\"param\":null}", .err = error.PermanentProviderFailure, .refusal = .policy, .report = "cyber_policy: This request has been flagged for potentially high-risk cyber activity." },
        .{ .event = "{\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"model_not_found\",\"message\":\"No such model.\"}}}", .err = error.PermanentProviderFailure, .refusal = .model_unavailable, .report = "model_not_found: No such model." },
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"server_error\",\"message\":\"Overloaded,\\ntry\\tlater.\"}}", .err = error.TemporaryProviderFailure, .refusal = null, .report = "server_error: Overloaded, try later." },
        .{ .event = "{\"type\":\"error\",\"code\":null,\"message\":\"Something failed.\"}", .err = error.TemporaryProviderFailure, .refusal = null, .report = "Something failed." },
        .{ .event = "{\"type\":\"error\",\"code\":\"insufficient_quota\",\"message\":7}", .err = error.PermanentProviderFailure, .refusal = .quota, .report = "insufficient_quota" },
        .{ .event = "{\"type\":\"error\",\"error\":{\"type\":\"usage_limit_reached\",\"message\":\"Limit\"}}", .err = error.PermanentProviderFailure, .refusal = .quota, .report = "usage_limit_reached: Limit" },
        .{ .event = "{\"type\":\"error\",\"error\":{\"code\":\"\",\"type\":\"usage_limit_reached\",\"message\":\"Limit\"}}", .err = error.TemporaryProviderFailure, .refusal = null, .report = "usage_limit_reached: Limit" },
        .{ .event = "{\"type\":\"error\",\"code\":\"bio_policy\",\"message\":\"" ++ long ++ "\"}", .err = error.PermanentProviderFailure, .refusal = .policy, .report = "bio_policy: " ++ comptime repeat("é", 128) ++ "…", .cut = .{ false, true } },
        .{ .event = "{\"type\":\"error\",\"code\":\"bio_policy\",\"message\":\"x" ++ long ++ "\"}", .err = error.PermanentProviderFailure, .refusal = .policy, .report = "bio_policy: x" ++ comptime repeat("é", 127) ++ "…", .cut = .{ false, true } },
        .{ .event = "{\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":null}}", .err = error.TemporaryProviderFailure, .refusal = null, .report = "" },
        .{ .event = "{\"type\":\"error\",\"code\":\"context_length_exceeded\",\"message\":\"Too\\u007flong.\"}", .err = error.ContextOverflow, .refusal = null, .report = "context_length_exceeded: Too long." },
    };
    for (cases) |case| {
        const sse = try std.mem.concat(std.testing.allocator, u8, &.{ "data: ", case.event, "\n\n" });
        defer std.testing.allocator.free(sse);
        try std.testing.expectError(case.err, validateTestingSse(&tmp, sse, 4096));
        try std.testing.expectEqual(case.refusal, testingProviderFailure().refusal);
        try expectReport(case.report, &testingProviderFailure().report);
        try expectCuts(case.cut, &testingProviderFailure().report);
    }
}

test "provider refusal preserves text and rejects malformed or incomplete candidates" {
    const refusal = "{\"type\":\"message\",\"id\":\"refused\",\"role\":\"assistant\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"Cannot help. é\\n\",\"text\":\"not the refusal\",\"annotations\":false,\"future\":true}]}";
    const done = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ refusal ++ "}\n\n";
    const completed = "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}\n\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result = try validateTestingSse(&tmp, done ++ completed, 4096);
    try std.testing.expectEqual(@as(u64, "Cannot help. é\n".len), result.output.answer_length);
    try std.testing.expectEqual(protocol.contentDigest("Cannot help. é\n"), result.output.answer_digest);
    try std.testing.expectEqual(protocol.contentDigest(refusal), result.first_item.content_digest);
    try std.testing.expectError(error.ProviderConnectionClosed, validateTestingSse(&tmp, done, 4096));
    try std.testing.expectError(error.IncompleteProviderOutput, validateTestingSse(&tmp, done ++ "data: {\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\"}}\n\n", 4096));
    const delta = "data: {\"type\":\"response.refusal.delta\",\"delta\":\"not an answer\"}\n\n";
    try std.testing.expectError(error.MissingProviderOutputItems, validateTestingSse(&tmp, delta ++ completed, 4096));
    const future = try validateTestingSse(&tmp, "data: {\"type\":\"response.refusal.future\",\"refusal\":\"not an answer\"}\n\n" ++ done ++ completed, 4096);
    try std.testing.expectEqual(protocol.contentDigest("Cannot help. é\n"), future.output.answer_digest);
    try std.testing.expectEqual(protocol.contentDigest(refusal), future.first_item.content_digest);
    const malformed = [_]struct { block: []const u8, failure: anyerror }{
        .{ .block = "{\"type\":\"refusal\"}", .failure = error.MissingProviderField },
        .{ .block = "{\"type\":\"refusal\",\"refusal\":null}", .failure = error.ExpectedJsonString },
        .{ .block = "{\"type\":\"refusal\",\"refusal\":\"a\",\"refusal\":\"b\"}", .failure = error.DuplicateJsonField },
        .{ .block = "{\"type\":\"future_refusal\",\"refusal\":\"no\"}", .failure = error.UnsupportedContentBlock },
    };
    for (malformed) |case| {
        const item = try std.testing.allocator.print("{{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{s}]}}", .{case.block});
        defer std.testing.allocator.free(item);
        const stream = try std.testing.allocator.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}\n\n{s}", .{ item, completed });
        defer std.testing.allocator.free(stream);
        try std.testing.expectError(case.failure, validateTestingSse(&tmp, stream, 4096));
    }
}

test "explicit compaction requires one private anchor and rejects Actions" {
    const anchor = "{\"type\":\"compaction\",\"id\":\"c1\",\"encrypted_content\":\"opaque\",\"created_by\":\"retained\",\"future\":null}";
    const sse = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ anchor ++ "}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp\",\"status\":\"completed\",\"output\":[]}}\n\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result = try validateTestingOperation(&tmp, sse, 4096, .compaction);
    try std.testing.expectEqual(@as(u64, 1), result.output.item_count);
    try std.testing.expectEqual(@as(u64, 0), result.output.call_count);
    try std.testing.expectEqual(output_format.OutputItemKind.compaction, result.first_item.kind);
    try std.testing.expectEqual(protocol.contentDigest(anchor), result.first_item.content_digest);
    const notification = "data: {\"type\":\"response.metadata\",\"metadata\":{}}\n\n";
    const with_metadata = try validateTestingOperation(&tmp, notification ++ sse, 4096, .compaction);
    try std.testing.expectEqual(@as(u64, 1), with_metadata.output.item_count);
    try std.testing.expectEqual(protocol.contentDigest(anchor), with_metadata.first_item.content_digest);
    try std.testing.expectError(error.UnsupportedProviderOutput, validateTestingSse(&tmp, sse, 4096));
    try std.testing.expectEqualStrings("unsupported_provider_output", failureCode(error.UnsupportedProviderOutput));
}

test "compaction accepts large opaque anchors after an incomplete added item" {
    const encrypted_bytes = &@as([8193]u8, @splat('x'));
    const anchor = try std.testing.allocator.print("{{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"{s}\",\"future\":{{\"nested\":[true,null]}}}}", .{encrypted_bytes});
    defer std.testing.allocator.free(anchor);
    const tail = "{\"type\":\"message\",\"id\":\"tail\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"after anchor\"}]}";
    const sse = try std.testing.allocator.print(
        "data: {{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"\"}}}}\n\n" ++
            "data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}\n\n" ++
            "data: {{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{s}}}\n\n" ++
            "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}}}\n\n",
        .{ anchor, tail },
    );
    defer std.testing.allocator.free(sse);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result = try validateTestingOperation(&tmp, sse, 4096, .compaction);
    try std.testing.expectEqual(@as(u64, 2), result.output.item_count);
    try std.testing.expectEqual(protocol.contentDigest(anchor), result.first_item.content_digest);
    try std.testing.expectEqual(@as(u64, "after anchor".len), result.output.answer_length);
}

test "compaction rejects missing double malformed unknown and Action candidates" {
    const cases = .{
        .{ "{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"\"}", error.ContinuationUnavailable },
        .{ "{\"type\":\"compaction\",\"id\":\"c\"}", error.ContinuationUnavailable },
        .{ "{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":null}", error.ExpectedJsonString },
        .{ "{\"type\":\"compaction_summary\",\"id\":\"c\",\"encrypted_content\":\"x\"}", error.UnsupportedItemType },
        .{ "{\"type\":\"function_call\",\"id\":\"c\",\"name\":\"bash\",\"call_id\":\"call\",\"arguments\":\"{}\"}", error.UnsupportedProviderOutput },
        .{ "{\"type\":\"message\",\"id\":\"c\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"not an anchor\"}]}", error.MissingCompactionItem },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (cases) |case| {
        const sse = try std.testing.allocator.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}\n\ndata: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}}}\n\n", .{case[0]});
        defer std.testing.allocator.free(sse);
        try std.testing.expectError(case[1], validateTestingOperation(&tmp, sse, 4096, .compaction));
    }
}

test "a later compaction item supersedes everything before it, and a first one nothing" {
    const first = "{\"type\":\"compaction\",\"id\":\"a\",\"encrypted_content\":\"first\"}";
    const last = "{\"type\":\"compaction\",\"id\":\"b\",\"encrypted_content\":\"last\"}";
    const between = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"unasked\"}]}";
    const after = "{\"type\":\"message\",\"id\":\"n\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"after\"}]}";
    const reasoning = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"thought\",\"summary\":[]}";
    const call = "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\"}";
    const deadline = "{\"type\":\"reasoning_deadline\",\"id\":\"rd\",\"deadline\":\"2026-12-13T01:41:46.637600058Z\",\"reason\":\"activated\"}";
    const reminder = "{\"type\":\"current_time_reminder\",\"id\":\"ctr\",\"current_time\":\"2026-12-12T02:07:50.144282885Z\"}";
    const clock = "{\"type\":\"clock_call\",\"id\":\"cc\",\"call_id\":\"k\"}";
    const clock_output = "{\"type\":\"clock_call_output\",\"id\":\"cco\",\"call_id\":\"k\",\"output\":\"2026-12-12T02:07:51Z\"}";
    const settings = "{\"type\":\"configuration_update\",\"reasoning\":{\"effort\":\"high\"}}";
    const Kept = struct { first: []const u8, items: u64, answer: u64 };
    const cases = [_]struct { items: []const []const u8, kept: anyerror!Kept }{
        .{ .items = &.{last}, .kept = .{ .first = last, .items = 1, .answer = 0 } },
        .{ .items = &.{ reasoning, first }, .kept = .{ .first = reasoning, .items = 2, .answer = 0 } },
        .{ .items = &.{ first, between }, .kept = .{ .first = first, .items = 2, .answer = "unasked".len } },
        .{ .items = &.{ reasoning, first, between }, .kept = .{ .first = reasoning, .items = 3, .answer = "unasked".len } },
        .{ .items = &.{ first, between, last }, .kept = .{ .first = last, .items = 1, .answer = 0 } },
        .{ .items = &.{ reasoning, first, between, last }, .kept = .{ .first = last, .items = 1, .answer = 0 } },
        .{ .items = &.{ first, last }, .kept = .{ .first = last, .items = 1, .answer = 0 } },
        .{ .items = &.{ first, between, last, after }, .kept = .{ .first = last, .items = 2, .answer = "after".len } },
        .{ .items = &.{ first, deadline, reminder, reasoning, last, deadline, reminder, reasoning, after }, .kept = .{ .first = last, .items = 5, .answer = "after".len } },
        .{ .items = &.{ deadline, reminder, first, clock, clock_output }, .kept = .{ .first = deadline, .items = 5, .answer = 0 } },
        .{ .items = &.{ settings, first }, .kept = error.UnsupportedProviderOutput },
        .{ .items = &.{ first, between, settings }, .kept = error.UnsupportedProviderOutput },
        .{ .items = &.{ first, settings, settings }, .kept = error.UnsupportedProviderOutput },
        .{ .items = &.{between}, .kept = error.MissingCompactionItem },
        .{ .items = &.{ reasoning, between }, .kept = error.MissingCompactionItem },
        .{ .items = &.{ call, first, between, last }, .kept = error.UnsupportedProviderOutput },
        .{ .items = &.{ first, call, last }, .kept = error.UnsupportedProviderOutput },
        .{ .items = &.{ first, between, last, call }, .kept = error.UnsupportedProviderOutput },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var single: ?u64 = null;
    for (cases) |case| {
        var sse: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer sse.deinit();
        for (case.items, 0..) |item, index| try sse.writer.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{s}}}\n\n", .{ index, item });
        try sse.writer.writeAll("data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}\n\n");
        const expected = case.kept catch |err| {
            try std.testing.expectError(err, validateTestingOperation(&tmp, sse.written(), 4096, .compaction));
            continue;
        };
        const result = try validateTestingOperation(&tmp, sse.written(), 4096, .compaction);
        try std.testing.expectEqual(expected.items, result.output.item_count);
        try std.testing.expectEqual(@as(u64, 0), result.first_item.ordinal);
        try std.testing.expectEqual(protocol.contentDigest(expected.first), result.first_item.content_digest);
        try std.testing.expectEqual(expected.answer, result.output.answer_length);
        if (expected.items == 1) {
            const alone = single orelse result.metadata_bytes;
            single = alone;
            try std.testing.expectEqual(alone, result.metadata_bytes);
        }
    }
}

test "a reply cut short refuses the settings it announced, and compaction accepts them announced first" {
    const call = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\"}}\n\n";
    const announced = "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"configuration_update\",\"id\":\"cfg\"}}\n\n";
    const cut = "data: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"r\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"output\":[]}}\n\n";
    const anchor = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"summary\"}}\n\n";
    const settings = "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"configuration_update\",\"id\":\"cfg\",\"reasoning\":{\"effort\":\"high\"}}}\n\n";
    const completed = "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}\n\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try validateTestingSse(&tmp, call ++ cut, 4096);
    try expectValidationError(error.UnsupportedProviderOutput, validateTestingSse(&tmp, call ++ announced ++ cut, 4096));
    const kept = try validateTestingOperation(&tmp, announced ++ anchor ++ settings ++ completed, 4096, .compaction);
    try std.testing.expectEqual(2, kept.output.item_count);
}

fn expectValidationError(expected: anyerror, result: anyerror!TestingValidation) !void {
    const failure: ?anyerror = if (result) |_| null else |err| err;
    try std.testing.expectEqual(@as(?anyerror, expected), failure);
}

test "terminal output agrees on which message answers" {
    const first = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"first\"}],\"phase\":";
    const second = "{\"type\":\"message\",\"id\":\"n\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"second\"}],\"phase\":";
    const stream = "data: " ++ testing_item_event ++ first ++ "\"commentary\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":" ++ second ++ "\"final_answer\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try validateTestingSse(&tmp, stream ++ first ++ "\"partial_answer\"}," ++ second ++ "\"final_\\u0061nswer\"}]}}\n\n", 4096);
    try expectValidationError(error.ContradictoryProviderOutput, validateTestingSse(&tmp, stream ++ first ++ "\"final_answer\"}," ++ second ++ "\"commentary\"}]}}\n\n", 4096));
}

test "terminal output agrees on decoded returned effort with or without an item ID" {
    const anchor = "{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"summary\"}";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "", "\"id\":\"cfg\"," }) |id| {
        const update = "{\"type\":\"configuration_update\"," ++ id ++ "\"reasoning\":{\"effort\":\"";
        const stream = "data: " ++ testing_item_event ++ anchor ++ "}\n\n" ++
            "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":" ++ update ++ "high\"}}}\n\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[" ++ anchor ++ "," ++ update;
        _ = try validateTestingOperation(&tmp, stream ++ "h\\u0069gh\"}}]}}\n\n", 4096, .compaction);
        try expectValidationError(error.ContradictoryProviderOutput, validateTestingOperation(&tmp, stream ++ "low\"}}]}}\n\n", 4096, .compaction));
    }
}

test "terminal output agrees on decoded fields and ordered parts" {
    const call =
        \\{"name":"f","call_id":"c","arguments":"{}"}
    ;
    const message =
        \\{"role":"assistant","content":[{"type":"output_text","text":"a"},{"type":"refusal","refusal":"b"}]}
    ;
    const search =
        \\{"status":"completed","action":{"type":"search","queries":["a","b"]}}
    ;
    const cases = [_]struct { codec_abi.OutputKind, []const u8, []const u8, bool }{
        .{ .function_call, call, "{\"arguments\":\"{}\", \"call_id\":\"c\",\"name\":\"\\u0066\"}", true },
        .{ .function_call, call, "{\"name\":\"f\",\"call_id\":\"c\",\"arguments\":\"\\u007b}\",\"future\":true}", true },
        .{ .function_call, call, "{\"name\":\"g\",\"call_id\":\"c\",\"arguments\":\"{}\"}", false },
        .{ .function_call, call, "{\"name\":\"f\",\"call_id\":\"d\",\"arguments\":\"{}\"}", false },
        .{ .function_call, call, "{\"name\":\"f\",\"call_id\":\"c\",\"arguments\":\"[]\",\"arguments\":\"{}\"}", false },
        .{ .function_call, call, "{\"name\":\"f\",\"call_id\":\"c\",\"arguments\":\"{}\",\"async\":true}", false },
        .{ .function_call, call, "{\"status\":\"incomplete\"," ++ call[1..], false },
        .{ .function_call, call, "{\"caller\":{\"type\":\"program\"}," ++ call[1..], false },
        .{ .function_call, call, "{\"namespace\":\"remote\"," ++ call[1..], false },
        .{ .function_call, call, "{\"encrypted_function_args\":\"opaque\"," ++ call[1..], false },
        .{ .message, message, "{\"role\":\"assistant\",\"content\":[{\"text\":\"a\",\"type\":\"output_text\"},{\"refusal\":\"b\",\"type\":\"refusal\"}]}", true },
        .{ .message, message, "{\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"a\",\"annotations\":[{\"type\":\"file_citation\"}]},{\"type\":\"refusal\",\"refusal\":\"b\"}]}", true },
        .{ .message, message, "{\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"A\",\"annotations\":[{\"type\":\"file_citation\"}]},{\"type\":\"refusal\",\"refusal\":\"b\"}]}", false },
        .{ .message, message, "{\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"A\"},{\"type\":\"refusal\",\"refusal\":\"b\"}]}", false },
        .{ .message, message, "{\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ab\"}]}", false },
        .{ .message, message, "{\"role\":\"assistant\",\"content\":[{\"type\":\"refusal\",\"refusal\":\"b\"},{\"type\":\"output_text\",\"text\":\"a\"}]}", false },
        .{ .message, message, "{\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"a\"},{\"type\":\"refusal\",\"refusal\":\"c\"}]}", false },
        .{ .web_search_call, search, "{\"action\":{\"queries\":[\"a\", \"b\"],\"type\":\"search\"},\"status\":\"completed\"}", true },
        .{ .web_search_call, search, "{\"status\":\"failed\",\"action\":{\"type\":\"search\",\"queries\":[\"a\",\"b\"]}}", true },
        .{ .web_search_call, search, "{\"status\":\"completed\",\"action\":{\"type\":\"search\",\"queries\":[\"b\",\"a\"]}}", true },
    };
    const answer = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |row| {
        errdefer std.debug.print("{t} vs {s}\n", .{ row[0], row[2] });
        const stream = try std.testing.allocator.print(
            "data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{{\"type\":\"{t}\",\"id\":\"i\",{s}}}\n\n" ++
                "data: {{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{s}}}\n\n" ++
                "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"r\",\"status\":\"completed\",\"output\":[{{\"type\":\"{t}\",\"id\":\"i\",{s},{s}]}}}}\n\n",
            .{ row[0], row[1][1..], answer, row[0], row[2][1..], answer },
        );
        defer std.testing.allocator.free(stream);
        const result = validateTestingSse(&tmp, stream, 4096);
        if (row[3]) _ = try result else try expectValidationError(error.ContradictoryProviderOutput, result);
    }
}

test "terminal output agrees with the complete streamed transcript and keeps the streamed bytes" {
    const reasoning = "{\"type\":\"reasoning\",\"id\":\"r\",\"status\":\"completed\",\"encrypted_content\":\"opaque\",\"future\":\"one\"}";
    const search = "{\"type\":\"web_search_call\",\"id\":\"s\",\"status\":\"completed\",\"action\":{\"type\":\"search\",\"query\":\"q\"}}";
    const first_call =
        \\{"type":"function_call","id":"f","call_id":"first","name":"bash","status":"completed","arguments":"{}","namespace":null}
    ;
    const reordered_call =
        \\{"arguments":"{}","call_id":"first","name":"b\u0061sh","type":"function_call","id":"f","namespace":"","async":false,"caller":{"type":"direct"},"encrypted_function_args":null}
    ;
    const expanded_answer =
        \\{"id":"m","type":"message","role":"assistant","content":[{"te\u0078t":"\u0061nswer", "type":"output_text"}],"future":42}
    ;
    const reordered_search =
        \\{"type":"web_search_call","id":"s","status":"completed","action":{ "query":"\u0071","type":"search"}}
    ;
    const second_call = "{\"type\":\"function_call\",\"id\":\"g\",\"name\":\"bash\",\"call_id\":\"second\",\"arguments\":\"{\\\"cmd\\\":\\\"two\\\"}\"}";
    const changed_call = "{\"type\":\"function_call\",\"id\":\"g\",\"name\":\"bash\",\"call_id\":\"second\",\"arguments\":\"{\\\"cmd\\\":\\\"three\\\"}\"}";
    const answer = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"answer\"}]}";
    const first_anchor = "{\"type\":\"compaction\",\"id\":\"a\",\"encrypted_content\":\"first\"}";
    const last_anchor = "{\"type\":\"compaction\",\"id\":\"b\",\"encrypted_content\":\"last\"}";
    const tail = "{\"type\":\"message\",\"id\":\"n\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"after anchor\"}]}";

    const reencrypted_reasoning = "{\"type\":\"reasoning\",\"id\":\"\\u0072\",\"status\":\"completed\",\"encrypted_content\":\"different\",\"future\":\"one\"}";
    const escaped_reasoning_ciphertext = "{\"type\":\"reasoning\",\"id\":\"r\",\"status\":\"completed\",\"encrypted_content\":\"o\\u0070aque\",\"future\":\"one\"}";
    const changed_reasoning_field = "{\"type\":\"reasoning\",\"id\":\"r\",\"status\":\"completed\",\"encrypted_content\":\"opaque\",\"future\":\"two\"}";
    const renamed_reasoning = "{\"type\":\"reasoning\",\"id\":\"other\",\"status\":\"completed\",\"encrypted_content\":\"opaque\",\"future\":\"one\"}";
    const message_with_reasoning_id = "{\"type\":\"message\",\"id\":\"r\",\"role\":\"assistant\",\"content\":[]}";

    const reencrypted_first_anchor = "{\"type\":\"compaction\",\"id\":\"\\u0061\",\"encrypted_content\":\"new\"}";
    const reencrypted_last_anchor = "{\"type\":\"compaction\",\"id\":\"b\",\"encrypted_content\":\"new\"}";
    const reasoning_with_anchor_id = "{\"type\":\"reasoning\",\"id\":\"a\",\"encrypted_content\":\"first\",\"summary\":[]}";
    const renamed_first_anchor = "{\"type\":\"compaction\",\"id\":\"other\",\"encrypted_content\":\"first\"}";
    const renamed_last_anchor = "{\"type\":\"compaction\",\"id\":\"other\",\"encrypted_content\":\"last\"}";

    const assistant_stream = &.{ reasoning, search, first_call, second_call, answer };
    const compaction_stream = &.{ first_anchor, answer, reasoning, last_anchor, tail };

    const Terminal = struct { name: []const u8, items: []const []const u8, agrees: bool = false };
    const scenarios = [_]struct {
        operation: output_format.ModelOperationKind,
        streamed: []const []const u8,
        terminals: []const Terminal,
        kept: []const u8,
        item_count: u64,
        call_count: u64,
    }{
        .{
            .operation = .assistant_response,
            .streamed = assistant_stream,
            .terminals = &.{
                .{ .name = "empty", .items = &.{}, .agrees = true },
                .{ .name = "exact", .items = assistant_stream, .agrees = true },
                .{ .name = "asynchronous call", .items = &.{ reasoning, search, "{\"type\":\"function_call\",\"id\":\"f\",\"name\":\"bash\",\"call_id\":\"first\",\"arguments\":\"{}\",\"async\":true}", second_call, answer } },
                .{ .name = "search identity", .items = &.{ reasoning, "{\"type\":\"web_search_call\",\"id\":\"s\"}", first_call, second_call, answer }, .agrees = true },
                .{ .name = "message presentation", .items = &.{ reasoning, search, first_call, second_call, "{\"type\":\"message\",\"id\":\"m\",\"phase\":null,\"content\":[{\"type\":\"output_text\",\"text\":\"answer\",\"annotations\":[]}]}" }, .agrees = true },
                .{ .name = "reordered call fields", .items = &.{ reasoning, search, reordered_call, second_call, answer }, .agrees = true },
                .{ .name = "reordered search action", .items = &.{ reasoning, reordered_search, first_call, second_call, answer }, .agrees = true },
                .{ .name = "escaped answer with an extra field", .items = &.{ reasoning, search, first_call, second_call, expanded_answer }, .agrees = true },
                .{ .name = "escaped reasoning identity and re-encryption", .items = &.{ reencrypted_reasoning, search, first_call, second_call, answer }, .agrees = true },
                .{ .name = "escaped reasoning ciphertext", .items = &.{ escaped_reasoning_ciphertext, search, first_call, second_call, answer }, .agrees = true },
                .{ .name = "changed reasoning open field", .items = &.{ changed_reasoning_field, search, first_call, second_call, answer }, .agrees = true },
                .{ .name = "missing answer", .items = &.{ reasoning, search, first_call, second_call } },
                .{ .name = "extra item", .items = &.{ reasoning, search, first_call, second_call, answer, tail } },
                .{ .name = "reordered calls", .items = &.{ reasoning, search, second_call, first_call, answer } },
                .{ .name = "changed reasoning ID", .items = &.{ renamed_reasoning, search, first_call, second_call, answer } },
                .{ .name = "different kind at the same ID", .items = &.{ message_with_reasoning_id, search, first_call, second_call, answer } },
                .{ .name = "search whitespace", .items = &.{ reasoning, "{ " ++ search[1..], first_call, second_call, answer }, .agrees = true },
                .{ .name = "changed call arguments", .items = &.{ reasoning, search, first_call, changed_call, answer } },
                .{ .name = "call whitespace", .items = &.{ reasoning, search, first_call, "{ " ++ second_call[1..], answer }, .agrees = true },
                .{ .name = "answer whitespace", .items = &.{ reasoning, search, first_call, second_call, "{ " ++ answer[1..] }, .agrees = true },
            },
            .kept = "item reasoning " ++ reasoning ++ "\n" ++
                "item web_search_call " ++ search ++ "\n" ++
                "item function_call " ++ first_call ++ "\n" ++
                "item function_call " ++ second_call ++ "\n" ++
                "item message " ++ answer ++ "\n",
            .item_count = 5,
            .call_count = 2,
        },
        .{
            .operation = .compaction,
            .streamed = compaction_stream,
            .terminals = &.{
                .{ .name = "empty", .items = &.{}, .agrees = true },
                .{ .name = "exact", .items = compaction_stream, .agrees = true },
                .{ .name = "escaped discarded anchor ID and re-encryption", .items = &.{ reencrypted_first_anchor, answer, reasoning, last_anchor, tail }, .agrees = true },
                .{ .name = "retained anchor re-encryption", .items = &.{ first_anchor, answer, reasoning, reencrypted_last_anchor, tail }, .agrees = true },
                .{ .name = "discarded reasoning re-encryption", .items = &.{ first_anchor, answer, reencrypted_reasoning, last_anchor, tail }, .agrees = true },
                .{ .name = "reordered discarded items", .items = &.{ answer, first_anchor, reasoning, last_anchor, tail } },
                .{ .name = "different discarded kind at the same ID", .items = &.{ reasoning_with_anchor_id, answer, reasoning, last_anchor, tail } },
                .{ .name = "changed discarded anchor ID", .items = &.{ renamed_first_anchor, answer, reasoning, last_anchor, tail } },
                .{ .name = "changed discarded reasoning ID", .items = &.{ first_anchor, answer, renamed_reasoning, last_anchor, tail } },
                .{ .name = "discarded message whitespace", .items = &.{ first_anchor, "{ " ++ answer[1..], reasoning, last_anchor, tail }, .agrees = true },
                .{ .name = "only retained items", .items = &.{ last_anchor, tail } },
                .{ .name = "changed retained anchor ID", .items = &.{ first_anchor, answer, reasoning, renamed_last_anchor, tail } },
                .{ .name = "retained message whitespace", .items = &.{ first_anchor, answer, reasoning, last_anchor, "{ " ++ tail[1..] }, .agrees = true },
                .{ .name = "reordered retained items", .items = &.{ first_anchor, answer, reasoning, tail, last_anchor } },
                .{ .name = "missing retained message", .items = &.{ first_anchor, answer, reasoning, last_anchor } },
            },
            .kept = "item compaction " ++ last_anchor ++ "\n" ++ "item message " ++ tail ++ "\n",
            .item_count = 2,
            .call_count = 0,
        },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (scenarios) |scenario| {
        for (scenario.terminals) |terminal| {
            errdefer std.debug.print("terminal output for {s}: {s}\n", .{ @tagName(scenario.operation), terminal.name });
            var sse: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer sse.deinit();
            for (scenario.streamed, 0..) |item, index| {
                try sse.writer.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{s}}}\n\n", .{ index, item });
            }
            try sse.writer.writeAll("data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[");
            for (terminal.items, 0..) |item, index| {
                try sse.writer.print("{s}{s}", .{ if (index == 0) "" else ",", item });
            }
            try sse.writer.writeAll("]}}\n\n");
            const result = validateTestingOperation(&tmp, sse.written(), 64 * 1024, scenario.operation);
            if (terminal.agrees) {
                const kept = try result;
                try std.testing.expectEqual(scenario.item_count, kept.output.item_count);
                try std.testing.expectEqual(scenario.call_count, kept.output.call_count);
                try std.testing.expectEqualStrings(scenario.kept, kept.items());
            } else {
                try expectValidationError(error.ContradictoryProviderOutput, result);
            }
        }
    }
}

test "pending finishes wait for their index and agree with earlier announcements" {
    const data = testing_item_event ++ "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}}";
    var stream: codecs.Stream = undefined;
    codecs.begin(&stream, pinned, .assistant_response);
    const done: Pending.Finish = .{ .data = data, .base = 0, .location = .{}, .item = codecs.interpretEvent(&stream, &testing_interpret.scratch, data).what.item };
    const same: Pending.Identity = .{ .kind = .message, .id_digest = protocol.contentDigest("m") };
    const cases = [_]struct { u64, ?Pending.Identity, anyerror!bool }{
        .{ 0, null, error.ContradictoryProviderOutput },
        .{ 1, null, true },
        .{ 1, same, true },
        .{ 2, null, false },
        .{ 2, same, false },
        .{ 2, .{ .kind = .reasoning, .id_digest = same.id_digest }, error.ContradictoryProviderOutput },
        .{ 2, .{ .kind = .message, .id_digest = protocol.contentDigest("other") }, error.ContradictoryProviderOutput },
    };
    for (cases) |row| {
        var pending: Pending = .{};
        if (row[1]) |added| try pending.announce(row[0], added);
        const result = pending.finish(1, row[0], &done);
        const ready = row[2] catch |err| {
            try std.testing.expectError(err, result);
            continue;
        };
        try std.testing.expectEqual(ready, try result);
        try std.testing.expectEqual(!ready, pending.ready(2) != null);
    }
}

test "Responses finished items are recorded by output index regardless of arrival order" {
    const items = [_]struct { kind: []const u8, whole: []const u8 }{
        .{ .kind = "message", .whole = "{\"type\":\"message\",\"id\":\"i0\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}" },
        .{ .kind = "function_call", .whole = "{\"type\":\"function_call\",\"id\":\"i1\",\"name\":\"bash\",\"call_id\":\"c1\",\"arguments\":\"{}\"}" },
        .{ .kind = "function_call", .whole = "{\"type\":\"function_call\",\"id\":\"i2\",\"name\":\"bash\",\"call_id\":\"c2\",\"arguments\":\"{}\"}" },
        .{ .kind = "function_call", .whole = "{\"type\":\"function_call\",\"id\":\"i3\",\"name\":\"bash\",\"call_id\":\"c3\",\"arguments\":\"{}\"}" },
    };
    const Row = struct {
        events: []const u8,
        listed: []const u8 = "",
        limited: bool = false,
        kept: anyerror!u8 = 4,
    };
    const contradicts: anyerror!u8 = error.ContradictoryProviderOutput;
    const rows = [_]Row{
        .{ .events = "a0 a1 d1 d0", .listed = "01", .kept = 2 },
        .{ .events = "a1 a0 d0 d1", .kept = 2 },
        .{ .events = "d1 a1 d0", .kept = 2 },
        .{ .events = "d1 d0 a1", .kept = 2 },
        .{ .events = "d1 A1 d0", .kept = 2 },
        .{ .events = "d1 d0 A1", .kept = 2 },
        .{ .events = "d1 K1 d0", .kept = 2 },
        .{ .events = "d1 d0 K1", .kept = 2 },
        .{ .events = "d1 d0", .kept = 2 },
        .{ .events = "a3 d2 d3 a1 d1 d0", .listed = "0123" },
        .{ .events = "d3 d1 d2 d0", .limited = true },
        .{ .events = "d0 d0", .kept = contradicts },
        .{ .events = "d1 d1 d0", .kept = contradicts },
        .{ .events = "d0 d2", .kept = contradicts },
        .{ .events = "a0 A1 d1 d0", .kept = contradicts },
        .{ .events = "a0 K1 d1 d0", .kept = contradicts },
        .{ .events = "a0 d0 a1 d1 a2 d2 a3 d3", .listed = "0123" },
        .{ .events = "a0 a1 a2 a3 d0 d1 d2 d3", .listed = "0123" },
        .{ .events = "a0 d0 a1 d1 a2 a3 d2 d3", .listed = "0123" },
        .{ .events = "a0 a1 d0 a2 d1 a3 d2 d3" },
        .{ .events = "d0 d1 d2 d3", .listed = "0123" },
        .{ .events = "d0 a1 a2 d1 d2 d3" },
        .{ .events = "a0 d0 a1 d1", .limited = true, .kept = 2 },
        .{ .events = "d0 d1", .listed = "01", .limited = true, .kept = 2 },
        .{ .events = "a0 d0 a1 d1 a2", .limited = true, .kept = 2 },
        .{ .events = "a0 d0 a1 d1 a2", .listed = "01", .limited = true, .kept = 2 },
        .{ .events = "a0 d0 a1 d1 a2", .listed = "012", .limited = true, .kept = 2 },
        .{ .events = "d0 d1 a3", .limited = true, .kept = contradicts },
        .{ .events = "d0 d1 a3", .listed = "01", .limited = true, .kept = contradicts },
        .{ .events = "d0 d1 a3 a2", .listed = "0123", .limited = true, .kept = 2 },
        .{ .events = "a0 a1 a2 a3 d0 d1", .limited = true, .kept = 2 },
        .{ .events = "a0 a1 a2 a3 d0 d1", .listed = "01", .limited = true, .kept = 2 },
        .{ .events = "a0 a1 a2 a3 d0 d1", .listed = "0123", .limited = true, .kept = 2 },
        .{ .events = "a0 a1 a2 a3 d0 d1", .listed = "012", .limited = true, .kept = 2 },
        .{ .events = "a0 a1 a2 a3 d0 d1", .listed = "0132", .limited = true, .kept = contradicts },
        .{ .events = "a0 a1 a2 a3 d0 d1", .listed = "0213", .limited = true, .kept = contradicts },
        .{ .events = "a0 a1 a2 a3 d0 d1", .listed = "2301", .limited = true, .kept = contradicts },
        .{ .events = "a0 a1 a2 a3 d0 d1", .listed = "23", .limited = true, .kept = contradicts },
        .{ .events = "a0 a1 a2 a3 d0 d1", .listed = "0", .limited = true, .kept = contradicts },
        .{ .events = "a0 a1 a2 a3 d0 d1", .listed = "01232", .limited = true, .kept = contradicts },
        .{ .events = "d0 d1", .listed = "012", .limited = true, .kept = contradicts },
        .{ .events = "a0 d0 a1 d1 A2", .listed = "012", .limited = true, .kept = contradicts },
        .{ .events = "K0 a1 a2 d0 d1", .limited = true, .kept = contradicts },
        .{ .events = "K0 a1 a2 d0 d1", .listed = "01", .limited = true, .kept = contradicts },
        .{ .events = "K0 a1 a2 d0 d1", .listed = "012", .limited = true, .kept = contradicts },
        .{ .events = "A0 a1 a2 d0 d1", .limited = true, .kept = contradicts },
        .{ .events = "A0 a1 a2 d0 d1", .listed = "01", .limited = true, .kept = contradicts },
        .{ .events = "A0 a1 a2 d0 d1", .listed = "012", .limited = true, .kept = contradicts },
        .{ .events = "a0 K1 a2 d0 d1", .limited = true, .kept = contradicts },
        .{ .events = "a0 K1 a2 d0 d1", .listed = "01", .limited = true, .kept = contradicts },
        .{ .events = "a0 K1 a2 d0 d1", .listed = "012", .limited = true, .kept = contradicts },
        .{ .events = "a0 A1 a2 d0 d1", .limited = true, .kept = contradicts },
        .{ .events = "a0 A1 a2 d0 d1", .listed = "01", .limited = true, .kept = contradicts },
        .{ .events = "a0 A1 a2 d0 d1", .listed = "012", .limited = true, .kept = contradicts },
        .{ .events = "d0 a2", .kept = error.UnfinishedProviderOutputItem },
        .{ .events = "d0 a2", .listed = "0", .kept = error.UnfinishedProviderOutputItem },
        .{ .events = "a1 d0", .kept = error.UnfinishedProviderOutputItem },
        .{ .events = "a0 a2", .kept = error.UnfinishedProviderOutputItem },
        .{ .events = "a0 a0 d0", .kept = 1 },
        .{ .events = "a0 A0 d0", .kept = contradicts },
        .{ .events = "a0 d0 a0", .kept = 1 },
        .{ .events = "a0 a1 d1", .kept = contradicts },
        .{ .events = "A0 d0", .kept = contradicts },
        .{ .events = "a0 A1 d0 d1", .kept = contradicts },
        .{ .events = "a0 K1 d0 d1", .kept = contradicts },
        .{ .events = "a0 A1 a2 d0 d1 d2", .kept = contradicts },
        .{ .events = "a0 a1 d0", .kept = error.UnfinishedProviderOutputItem },
        .{ .events = "a0 a1 d0", .listed = "01", .kept = error.UnfinishedProviderOutputItem },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (rows) |row| {
        errdefer std.debug.print("events {s}, listed {s}, limited {}\n", .{ row.events, row.listed, row.limited });
        var sse: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer sse.deinit();
        var events = std.mem.tokenizeScalar(u8, row.events, ' ');
        while (events.next()) |event| {
            const index = event[1] - '0';
            switch (event[0]) {
                'd' => try sse.writer.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{s}}}\n\n", .{ index, items[index].whole }),
                else => try sse.writer.print("data: {{\"type\":\"response.output_item.added\",\"output_index\":{d},\"item\":{{\"type\":\"{s}\",\"id\":\"{s}{d}\"}}}}\n\n", .{
                    index,
                    if (event[0] == 'K') "reasoning" else items[index].kind,
                    if (event[0] == 'A') "other" else "i",
                    index,
                }),
            }
        }
        try sse.writer.writeAll(if (row.limited)
            "data: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"r\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"output\":["
        else
            "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[");
        for (row.listed, 0..) |digit, at| try sse.writer.print("{s}{s}", .{ if (at == 0) "" else ",", items[digit - '0'].whole });
        try sse.writer.writeAll("]}}\n\n");
        const result = validateTestingSse(&tmp, sse.written(), 64 * 1024);
        const count = row.kept catch |expected| {
            try expectValidationError(expected, result);
            continue;
        };
        const accepted = try result;
        try std.testing.expectEqual(@as(u64, count), accepted.output.item_count);
        try std.testing.expectEqual(@as(u64, count - 1), accepted.output.call_count);
        var kept: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer kept.deinit();
        for (items[0..count]) |item| try kept.writer.print("item {s} {s}\n", .{ item.kind, item.whole });
        try std.testing.expectEqualStrings(kept.written(), accepted.items());
    }
}

test "late announcements cannot change superseded compaction items" {
    const stream = "data: " ++ testing_item_event ++ "{\"type\":\"compaction\",\"id\":\"a\",\"encrypted_content\":\"first\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"compaction\",\"id\":\"b\",\"encrypted_content\":\"last\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"compaction\",\"id\":\"";
    const ending = "\"}}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}\n\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try validateTestingOperation(&tmp, stream ++ "\\u0061" ++ ending, 4096, .compaction);
    _ = try validateTestingOperation(&tmp, stream ++ "b" ++ ending, 4096, .compaction);
}

test "a Responses reply may hold 64 items open at once and reuses a finished item's place" {
    const limit = Pending.limit;
    const rows = [_]struct { early: usize, count: usize, renamed: ?usize = null, refused: ?anyerror = null }{
        .{ .early = 0, .count = limit },
        .{ .early = 0, .count = limit + 1, .refused = error.InvalidProviderIndex },
        .{ .early = 1, .count = limit + 1 },
        .{ .early = 1, .count = limit + 2, .refused = error.InvalidProviderIndex },
        .{ .early = 1, .count = limit + 1, .renamed = limit, .refused = error.ContradictoryProviderOutput },
        .{ .early = limit, .count = 2 * limit },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (rows) |row| {
        errdefer std.debug.print("early {d}, count {d}\n", .{ row.early, row.count });
        var sse: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer sse.deinit();
        const first = @min(limit, row.count);
        const steps = [_]struct { event: []const u8, from: usize, to: usize, renamed: ?usize = null }{
            .{ .event = "added", .from = 0, .to = first, .renamed = row.renamed },
            .{ .event = "done", .from = 0, .to = row.early },
            .{ .event = "added", .from = first, .to = row.count, .renamed = row.renamed },
            .{ .event = "done", .from = row.early, .to = row.count },
            .{ .event = "added", .from = 0, .to = row.count, .renamed = row.count - 1 },
        };
        for (steps) |step| for (step.from..step.to) |index| {
            const name = if (step.renamed == index) "other" else "i";
            try sse.writer.print("data: {{\"type\":\"response.output_item.{s}\",\"output_index\":{d},\"item\":{{\"type\":\"function_call\",\"id\":\"{s}{d}\",\"name\":\"bash\",\"call_id\":\"c{d}\",\"arguments\":\"{{}}\"}}}}\n\n", .{ step.event, index, name, index, index });
        };
        try sse.writer.writeAll("data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}\n\n");
        const result = validateTestingSse(&tmp, sse.written(), 256 * 1024);
        if (row.refused) |expected| {
            try std.testing.expectError(expected, result);
        } else try std.testing.expectEqual(@as(u64, row.count), (try result).output.call_count);
    }
}

test "a reasoning reply that announces parallel calls together and re-encrypts at completion is accepted" {
    const reasoning = "{\"type\":\"reasoning\",\"id\":\"rs\",\"status\":\"completed\",\"encrypted_content\":\"streamed\",\"summary\":[]}";
    const reencrypted = "{\"type\":\"reasoning\",\"id\":\"rs\",\"status\":\"completed\",\"encrypted_content\":\"terminal\",\"summary\":[]}";
    const message = "{\"type\":\"message\",\"id\":\"msg\",\"status\":\"completed\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Checking.\",\"annotations\":[]}]}";
    const items = comptime blk: {
        var list: [6][]const u8 = .{ reasoning, message, undefined, undefined, undefined, undefined };
        for (list[2..], 0..) |*call, index| call.* = std.fmt.comptimePrint("{{\"type\":\"function_call\",\"id\":\"fc{d}\",\"status\":\"completed\",\"name\":\"bash\",\"call_id\":\"call{d}\",\"arguments\":\"{{}}\"}}", .{ index, index });
        break :blk list;
    };
    var sse: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sse.deinit();
    const order = [_]struct { u8, usize }{ .{ 'a', 0 }, .{ 'd', 0 }, .{ 'a', 1 }, .{ 'd', 1 }, .{ 'a', 2 }, .{ 'a', 3 }, .{ 'a', 4 }, .{ 'a', 5 }, .{ 'd', 2 }, .{ 'd', 3 }, .{ 'd', 4 }, .{ 'd', 5 } };
    for (order) |event| {
        try sse.writer.print("data: {{\"type\":\"response.output_item.{s}\",\"output_index\":{d},\"item\":{s}}}\n\n", .{ if (event[0] == 'a') "added" else "done", event[1], items[event[1]] });
    }
    try sse.writer.writeAll("data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[" ++ reencrypted);
    for (items[1..]) |item| try sse.writer.print(",{s}", .{item});
    try sse.writer.writeAll("]}}\n\ndata: [DONE]\n\n");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingSse(&tmp, sse.written(), 64 * 1024);
    try std.testing.expectEqual(@as(u64, 6), accepted.output.item_count);
    try std.testing.expectEqual(@as(u64, 4), accepted.output.call_count);
    try std.testing.expectEqual(protocol.contentDigest(reasoning), accepted.first_item.content_digest);
}

test "SSE staging gives the grammar the same whole events under every line framing" {
    const item = "{\"type\":\"message\",\"id\":\"a\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"hi\"}]}";
    const done = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ item ++ "}";
    const completed = "{\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[" ++ item ++ "]}}";
    const done_a = "{\"type\":\"response.output_item.done\",";
    const done_b = "\"output_index\":0,\"item\":" ++ item ++ "}";
    const completed_a = "{\"type\":\"response.completed\",";
    const completed_b = "\"response\":{\"id\":\"r\",\"status\":\"completed\",";
    const completed_c = "\"output\":[" ++ item ++ "]}}";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const reference = try validateTestingSse(&tmp, "data: " ++ done ++ "\n\ndata: " ++ completed ++ "\n\n", 4096);
    const framings = [_][]const u8{
        "data: " ++ done ++ "\r\n\r\ndata: " ++ completed ++ "\r\n\r\n",
        "data: " ++ done ++ "\r\rdata: " ++ completed ++ "\r\r",
        "data: " ++ done_a ++ "\ndata: " ++ done_b ++ "\n\ndata: " ++ completed ++ "\n\n",
        "data: " ++ done_a ++ "\r\ndata: " ++ done_b ++ "\r\n\r\ndata: " ++ completed_a ++ "\r\ndata: " ++ completed_b ++ "\r\ndata: " ++ completed_c ++ "\r\n\r\n",
        "data: " ++ done ++ "\n\ndata: " ++ completed_a ++ "\rdata: " ++ completed_b ++ "\rdata: " ++ completed_c ++ "\r\r",
        "data: " ++ done ++ "\n\ndata:\ndata: " ++ completed ++ "\n\n",
    };
    for (framings) |framing| {
        const result = try validateTestingSse(&tmp, framing, 4096);
        try std.testing.expectEqual(reference.output.item_count, result.output.item_count);
        try std.testing.expectEqual(reference.output.answer_length, result.output.answer_length);
        try std.testing.expectEqual(reference.output.answer_digest, result.output.answer_digest);
        try std.testing.expectEqual(reference.first_item.content_digest, result.first_item.content_digest);
    }
    try std.testing.expectError(error.IncompleteSseEvent, validateTestingSse(&tmp, "data: " ++ done ++ "\n\ndata: " ++ completed_a ++ "\ndata: " ++ completed_b ++ "\n", 4096));
    try std.testing.expectError(error.IncompleteSseEvent, validateTestingSse(&tmp, "data: " ++ done ++ "\n\ndata: " ++ completed ++ "\n", 4096));
    try std.testing.expectError(error.ProviderConnectionClosed, validateTestingSse(&tmp, "data: " ++ done ++ "\n\ndata:\n\n", 4096));
}

test "SSE line framing accepts spec fields and line endings without losing validation" {
    const item = "{\"type\":\"message\",\"id\":\"a\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"hi\"}]}";
    const done = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ item ++ "}";
    const completed = "{\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[" ++ item ++ "]}}";
    const accepted = [_][]const u8{
        "id: 42\ndata:\n\ndata: " ++ done ++ "\n\ndata: " ++ completed ++ "\n\n",
        "data: " ++ done ++ "\n\ndata\n\ndata: " ++ completed ++ "\n\ndata: \r\n\r\n",
        "data: " ++ done ++ "\n\ndata: " ++ completed ++ "\n\n",
        "data: " ++ done ++ "\r\n\r\ndata: " ++ completed ++ "\r\n\r\n",
        "data:" ++ done ++ "\n\ndata:" ++ completed ++ "\n\n",
        ": comment\nevent: x\nid: 1\nretry: 5\ndata: " ++ done ++ "\n\ndata: " ++ completed ++ "\n\ndata: [DONE]\n\n",
        "data: " ++ done ++ "\n\ndata: " ++ completed ++ "\r\n\r\ndata:[DONE]\r\n\r\n",
        "data: " ++ done ++ "\n\ndata: " ++ completed ++ "\n\r",
        "data: " ++ done ++ "\r\rdata: " ++ completed ++ "\r\r",
        "\xef\xbb\xbfdata: " ++ done ++ "\n\ndata: " ++ completed ++ "\n\n",
        "bogus: x\nfield-without-colon\ndatax: ignored\nevent\nid\nretry\ndata: " ++ done ++ "\n\ndata: " ++ completed ++ "\n\n",
        "data\ndata: " ++ done ++ "\ndata:\n\ndata: " ++ completed ++ "\n\n",
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (accepted) |stream| {
        const result = try validateTestingSse(&tmp, stream, 4096);
        try std.testing.expectEqual(@as(u64, 2), result.output.answer_length);
        try std.testing.expectEqual(protocol.contentDigest("hi"), result.output.answer_digest);
        try std.testing.expectEqual(protocol.contentDigest(item), result.first_item.content_digest);
    }
    const rejected = [_]struct { anyerror, []const u8 }{
        .{ error.ProviderConnectionClosed, "dat: " ++ done ++ "\n\n" },
        .{ error.ProviderConnectionClosed, "data:\n\n" },
        .{ error.ProviderConnectionClosed, "data: \r\n\r\n" },
        .{ error.UnexpectedJsonEnd, "data:  \n\n" },
        .{ error.UnexpectedJsonEnd, "data:\ndata:\n\n" },
        .{ error.TrailingJson, "data: " ++ done ++ "\ndata: " ++ done ++ "\n\n" },
        .{ error.IncompleteSseEvent, "data: " ++ done ++ "\n\ndata: " ++ completed ++ "\n" },
        .{ error.IncompleteSseEvent, "data: " ++ done ++ "\n\ndata: " ++ completed },
        .{ error.ContradictoryProviderOutput, "data: " ++ done ++ "\n\ndata: [DONE]\n\n" },
        .{ error.LateProviderOutput, "data: " ++ done ++ "\n\ndata: " ++ completed ++ "\n\ndata: [DONE]\n\ndata: " ++ done ++ "\n\n" },
    };
    for (rejected) |case| try std.testing.expectError(case[0], validateTestingSse(&tmp, case[1], 4096));
}

test "SSE multiline data inserts exact newlines into retained items" {
    const fields = "\"type\":\"message\",\"id\":\"a\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"hi é\"}]}";
    const item = "{\n" ++ fields;
    const stream = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\r\n" ++
        ": keepalive\r\nfuture: ignored\r\ndata: " ++ fields ++ "}\r\n\r\n" ++
        "data: {\"type\":\"response.completed\",\rdata: \"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}\r\r";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingSse(&tmp, stream, 4096);
    try std.testing.expectEqual(@as(u64, "hi é".len), accepted.output.answer_length);
    try std.testing.expectEqual(protocol.contentDigest("hi é"), accepted.output.answer_digest);
    try std.testing.expectEqual(protocol.contentDigest(item), accepted.first_item.content_digest);
    try std.testing.expectError(error.InvalidJsonString, validateTestingSse(&tmp, "data: {\"type\":\"future.\ndata: notice\"}\n\n", 4096));
    try std.testing.expectError(error.UnexpectedJsonDelimiter, validateTestingSse(&tmp, "data: [DO\ndata: NE]\n\n", 4096));
    const prefix = ": raw-only prefix\nfuture: ignored\ndata: {\"type\":\"notice\"}\n\n";
    try std.testing.expectError(error.MissingProviderField, validateTestingSse(&tmp, prefix ++ "data: {\"type\":\"response.output_item.done\",\ndata: \"output_index\":0}\n\n", 4096));
    const rejection = testing_interpretation.rejected.location;
    try std.testing.expectEqual(prefix.len + "data: ".len, rejection.byte_offset);
    try std.testing.expectEqual(.item, rejection.stage);
}

test "SSE decoded data shares scratch charges and retains failed unlink ownership" {
    const done = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}}";
    const terminal = "{\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}";
    const raw = "data: " ++ done ++ "\n\ndata: " ++ terminal ++ "\n\n";
    const decoded = done ++ terminal;
    for ([_]u64{ 0, 1 }) |shortfall| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const source = try tmp.dir.createFile(std.testing.io, "raw", .{ .read = true });
        defer source.close(std.testing.io);
        try source.writeStreamingAll(std.testing.io, raw);
        var root_buffer: [protocol.max_store_bytes]u8 = undefined;
        const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
        var used: std.atomic.Value(u64) = .init(raw.len);
        const budget = ScratchBudget{ .used = &used, .limit = raw.len + decoded.len + 6 * output_format.output_metadata_record_bytes - shortfall };
        var retained: ?named_scratch.Owner = null;
        const descriptors = @import("os/descriptor_limit.zig");
        const baseline = (try descriptors.observe(std.testing.io)).open_descriptors;
        var metadata = try output_format.OutputMetadataWriter.init(std.testing.io, root, "metadata", budget, .{}, &retained);
        var data: EventData = undefined;
        try data.init(std.testing.io, root, "response-9-1.tmp", budget, false, &retained);
        try std.testing.expectEqual(baseline + 2, (try descriptors.observe(std.testing.io)).open_descriptors);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "response-9-1.tmp", .{}));
        if (shortfall == 0) {
            const result = try validate(source, raw.len, &metadata, &data, pinned, .assistant_response);
            var buffer: [raw.len]u8 = undefined;
            try std.testing.expectEqual(decoded.len, try result.source.readPositionalAll(std.testing.io, buffer[0..decoded.len], 0));
            try std.testing.expectEqualStrings(decoded, buffer[0..decoded.len]);
            try std.testing.expectEqual(budget.limit, used.load(.acquire));
        } else {
            try std.testing.expectError(error.EventDataScratchExhausted, validate(source, raw.len, &metadata, &data, pinned, .assistant_response));
            try std.testing.expectEqual(raw.len + done.len + 6 * output_format.output_metadata_record_bytes, used.load(.acquire));
        }
        var buffer: [raw.len]u8 = undefined;
        try std.testing.expectEqual(raw.len, try source.readPositionalAll(std.testing.io, &buffer, 0));
        try std.testing.expectEqualStrings(raw, &buffer);
        metadata.deinit();
        data.deinit();
        try std.testing.expectEqual(baseline, (try descriptors.observe(std.testing.io)).open_descriptors);
        try std.testing.expectEqual(@as(u64, raw.len), used.load(.acquire));
        try std.testing.expectError(error.InjectedEventDataUnlinkFailure, data.init(std.testing.io, root, "response-9-1.tmp", budget, true, &retained));
        try std.testing.expect(named_scratch.isOwned("response-9-1.tmp"));
        try std.testing.expectError(error.InjectedScratchRemovalFailure, retained.?.reclaim(root));
        try std.testing.expectEqual(baseline + 1, (try descriptors.observe(std.testing.io)).open_descriptors);
        retained.?.resources.?.removal = .native;
        try std.testing.expectEqual(named_scratch.Reclamation.removed, try retained.?.reclaim(root));
        try std.testing.expectEqual(baseline, (try descriptors.observe(std.testing.io)).open_descriptors);
        try std.testing.expectEqual(@as(u64, raw.len), used.load(.acquire));
        budget.release(raw.len);
        try std.testing.expectEqual(@as(u64, 0), used.load(.acquire));
    }
}

test "metadata exhaustion reports the deferred finish being written" {
    const later = "{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"reasoning\",\"id\":\"r\"}}";
    const first = testing_item_event ++ "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}}";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const raw = "data: " ++ later ++ "\n\ndata: " ++ first ++ "\n\n";
    try std.testing.expectError(error.MetadataScratchExhausted, validateTestingSse(&tmp, raw, 6 * output_format.output_metadata_record_bytes));
    const location = testing_interpretation.rejected.location;
    try std.testing.expectEqual(.item, location.stage);
    try std.testing.expectEqual(@as(?u64, 1), location.output_index);
    try std.testing.expectEqual(@as(u64, std.mem.indexOf(u8, raw, later).?), location.byte_offset);
}

test "an event's data is charged whole before its metadata from a shared budget" {
    const done = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]},\"padding\":\"p\"}";
    const raw = "data: " ++ done ++ "\n\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try tmp.dir.createFile(std.testing.io, "raw", .{ .read = true });
    defer source.close(std.testing.io);
    try source.writeStreamingAll(std.testing.io, raw);
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = done.len + output_format.output_metadata_record_bytes };
    var retained: ?named_scratch.Owner = null;
    var metadata = try output_format.OutputMetadataWriter.init(std.testing.io, root, "metadata", budget, .{}, &retained);
    defer metadata.deinit();
    var data: EventData = undefined;
    try data.init(std.testing.io, root, "data", budget, false, &retained);
    defer data.deinit();
    try std.testing.expectError(error.MetadataScratchExhausted, validate(source, raw.len, &metadata, &data, pinned, .assistant_response));
    try std.testing.expectEqual(budget.limit, used.load(.acquire));
    try std.testing.expectEqual(.item, testing_interpretation.rejected.location.stage);
}

test "the event data keeps only the events its metadata points into" {
    const added = "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m\"}}";
    const delta = "{\"type\":\"response.output_text.delta\",\"output_index\":0,\"item_id\":\"m\",\"content_index\":0,\"delta\":\"ok\"}";
    const done = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}}";
    const completed = "{\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}]}}";
    const raw = "data: " ++ added ++ "\n\ndata: " ++ delta ++ "\n\ndata: " ++ delta ++ "\n\ndata: " ++ done ++ "\n\ndata: " ++ completed ++ "\n\ndata: [DONE]\n\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source = try tmp.dir.createFile(std.testing.io, "raw", .{ .read = true });
    defer source.close(std.testing.io);
    try source.writeStreamingAll(std.testing.io, raw);
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var used: std.atomic.Value(u64) = .init(0);
    const budget = ScratchBudget{ .used = &used, .limit = 64 * 1024 };
    var retained: ?named_scratch.Owner = null;
    var metadata = try output_format.OutputMetadataWriter.init(std.testing.io, root, "metadata", budget, .{}, &retained);
    defer metadata.deinit();
    var data: EventData = undefined;
    try data.init(std.testing.io, root, "data", budget, false, &retained);
    defer data.deinit();
    const validated = try validate(source, raw.len, &metadata, &data, pinned, .assistant_response);
    try std.testing.expectEqual(@as(u64, done.len + completed.len), validated.source_length);
    try std.testing.expectEqual(@as(u64, done.len + completed.len), data.charged);
}

test "a 4 MiB reasoning item interprets whole as one event" {
    const summary = 4 * 1024 * 1024;
    const head = "{\"type\":\"reasoning\",\"id\":\"r\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"";
    const tail = "\"}],\"encrypted_content\":\"opaque\"}";
    const message = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}";
    const item = try std.testing.allocator.alloc(u8, head.len + summary + tail.len);
    defer std.testing.allocator.free(item);
    @memcpy(item[0..head.len], head);
    @memset(item[head.len..][0..summary], 'x');
    @memcpy(item[head.len + summary ..], tail);
    var stream: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stream.deinit();
    try stream.writer.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}\n\n", .{item});
    try stream.writer.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{s}}}\n\n", .{message});
    try stream.writer.print("data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"r\",\"status\":\"completed\",\"output\":[{s},{s}]}}}}\n\n", .{ item, message });
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingSse(&tmp, stream.written(), 64 * 1024);
    try std.testing.expectEqual(@as(u64, 2), accepted.output.item_count);
    try std.testing.expectEqual(@as(u64, "done".len), accepted.output.answer_length);
    try std.testing.expectEqual(@as(u64, item.len), accepted.first_item.length);
    try std.testing.expectEqual(@as(u64, summary), accepted.first_part.?.decoded_length);
}

test "synthetic gpt-6-luna shaped commentary interleaves calls and selects final answer" {
    const before = "{\"type\":\"message\",\"id\":\"before\",\"role\":\"assistant\",\"phase\":\"commentary\",\"content\":[{\"type\":\"output_text\",\"text\":\"Inspecting files\"}]}";
    const call = "{\"type\":\"function_call\",\"id\":\"call\",\"name\":\"bash\",\"call_id\":\"k\",\"arguments\":\"{}\"}";
    const between = "{\"type\":\"message\",\"id\":\"between\",\"role\":\"assistant\",\"phase\":\"commentary\",\"content\":[{\"type\":\"output_text\",\"text\":\"Checking results\"}]}";
    const final = "{\"type\":\"message\",\"id\":\"final\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"Only this answer\"}]}";
    const stream = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ before ++ "}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":" ++ call ++ "}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":2,\"item\":" ++ between ++ "}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":3,\"item\":" ++ final ++ "}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"synthetic-luna\",\"model\":\"gpt-6-luna\",\"status\":\"completed\",\"output\":[" ++ before ++ "," ++ call ++ "," ++ between ++ "," ++ final ++ "]}}\n\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingSse(&tmp, stream, 64 * 1024);
    try std.testing.expectEqual(@as(u64, 4), accepted.output.item_count);
    try std.testing.expectEqual(@as(u64, 1), accepted.output.call_count);
    try std.testing.expectEqual(@as(u64, "Only this answer".len), accepted.output.answer_length);
    try std.testing.expectEqual(protocol.contentDigest("Only this answer"), accepted.output.answer_digest);
}

test "completed empty assistant answers are valid with or without a final phase" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "", ",\"phase\":\"final_answer\"" }) |phase| {
        for ([_]struct { encoded: []const u8, answer: []const u8 }{
            .{ .encoded = "", .answer = "" },
            .{ .encoded = " \\t\\r\\n", .answer = "" },
            .{ .encoded = "\u{85}\u{a0}\u{1680}\u{2000}\u{200a}\u{2028}\u{2029}\u{202f}\u{205f}\u{3000}", .answer = "" },
            .{ .encoded = "\\u00a0\\u2003\\u000b\\u000c", .answer = "" },
            .{ .encoded = " \\té\\n ", .answer = " \té\n " },
            .{ .encoded = "\\u200b", .answer = "\u{200b}" },
            .{ .encoded = "\\u0000", .answer = "\x00" },
        }) |case| {
            const item = try std.testing.allocator.print(
                "{{\"type\":\"message\",\"id\":\"empty\",\"role\":\"assistant\"{s},\"content\":[{{\"type\":\"output_text\",\"text\":\"{s}\"}}]}}",
                .{ phase, case.encoded },
            );
            defer std.testing.allocator.free(item);
            const sse = try std.testing.allocator.print(
                "data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}\n\n" ++
                    "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"r\",\"status\":\"completed\",\"output\":[{s}]}}}}\n\n",
                .{ item, item },
            );
            defer std.testing.allocator.free(sse);
            const accepted = try validateTestingSse(&tmp, sse, 4096);
            try std.testing.expectEqual(@as(u64, 1), accepted.output.item_count);
            try std.testing.expectEqual(@as(u64, 0), accepted.output.call_count);
            try std.testing.expectEqual(@as(?u64, 0), accepted.output.answer_item_ordinal);
            try std.testing.expectEqual(@as(u64, case.answer.len), accepted.output.answer_length);
            try std.testing.expectEqual(protocol.contentDigest(case.answer), accepted.output.answer_digest);
        }
    }
}

test "partial answer fixture selects only the final answer" {
    const partial = "{\"id\":\"msg_partial\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"First result.\"}],\"phase\":\"partial_answer\"}";
    const final = "{\"id\":\"msg_final\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"Final result.\"}],\"phase\":\"final_answer\"}";
    const stream = "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"id\":\"msg_partial\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[],\"phase\":\"partial_answer\"}}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"First result.\"}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ partial ++ "}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":" ++ final ++ "}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp1\",\"status\":\"completed\",\"output\":[" ++ partial ++ "," ++ final ++ "]}}\n\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingSse(&tmp, stream, 4096);
    try std.testing.expectEqual(@as(u64, 2), accepted.output.item_count);
    try std.testing.expectEqual(@as(?u64, 1), accepted.output.answer_item_ordinal);
    try std.testing.expectEqual(@as(u64, "Final result.".len), accepted.output.answer_length);
    try std.testing.expectEqual(protocol.contentDigest("Final result."), accepted.output.answer_digest);
}

test "message phases select one answer without dropping or concatenating text" {
    const cases = [_]struct { first: []const u8, second: []const u8, answer: ?[]const u8 = null, failure: ?anyerror = null }{
        .{ .first = "", .second = "", .answer = "second é" },
        .{ .first = ",\"phase\":null", .second = "", .answer = "second é" },
        .{ .first = ",\"phase\":\"commentary\"", .second = ",\"phase\":\"final_answer\"", .answer = "second é" },
        .{ .first = ",\"phase\":\"partial_answer\"", .second = ",\"phase\":\"final_answer\"", .answer = "second é" },
        .{ .first = ",\"phase\":\"final_answer\"", .second = ",\"phase\":\"partial_answer\"", .answer = "first" },
        .{ .first = ",\"phase\":\"partial_answer\"", .second = "", .failure = error.MissingAssistantAnswer },
        .{ .first = ",\"phase\":\"partial_answer\",\"end_turn\":false", .second = "", .failure = error.MissingAssistantAnswer },
        .{ .first = "", .second = ",\"phase\":\"partial_answer\"", .failure = error.MissingAssistantAnswer },
        .{ .first = ",\"phase\":\"partial_answer\"", .second = ",\"phase\":\"commentary\"", .failure = error.MissingAssistantAnswer },
        .{ .first = ",\"phase\":\"partial_answer\"", .second = ",\"phase\":\"partial_answer\"", .failure = error.MissingAssistantAnswer },
        .{ .first = "", .second = ",\"phase\":\"final_answer\"", .answer = "second é" },
        .{ .first = ",\"phase\":\"final_answer\"", .second = ",\"phase\":\"commentary\"", .answer = "first" },
        .{ .first = ",\"phase\":\"final_answer\"", .second = "", .answer = "first" },
        .{ .first = ",\"phase\":\"commentary\"", .second = "", .failure = error.MissingAssistantAnswer },
        .{ .first = "", .second = ",\"phase\":\"commentary\"", .failure = error.MissingAssistantAnswer },
        .{ .first = ",\"phase\":\"final_answer\"", .second = ",\"phase\":\"final_answer\"", .failure = error.MultipleFinalAnswers },
        .{ .first = ",\"phase\":\"analysis\"", .second = "", .failure = error.UnsupportedMessagePhase },
        .{ .first = ",\"phase\":\"partial_answers\"", .second = ",\"phase\":\"final_answer\"", .failure = error.UnsupportedMessagePhase },
        .{ .first = ",\"phase\":42", .second = "", .failure = error.ExpectedJsonString },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |case| {
        const sse = try std.testing.allocator.print(
            "data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{{\"type\":\"message\",\"id\":\"a\",\"role\":\"assistant\"{s},\"content\":[{{\"type\":\"output_text\",\"text\":\"first\"}}]}}}}\n\n" ++
                "data: {{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{{\"type\":\"message\",\"id\":\"b\",\"role\":\"assistant\"{s},\"content\":[{{\"type\":\"output_text\",\"text\":\"second é\"}}]}}}}\n\n" ++
                "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}}}\n\n",
            .{ case.first, case.second },
        );
        defer std.testing.allocator.free(sse);
        if (case.failure) |failure| {
            try std.testing.expectError(failure, validateTestingSse(&tmp, sse, 64 * 1024));
        } else {
            const accepted = try validateTestingSse(&tmp, sse, 64 * 1024);
            try std.testing.expectEqual(@as(u64, 2), accepted.output.item_count);
            try std.testing.expectEqual(@as(u64, case.answer.?.len), accepted.output.answer_length);
            try std.testing.expectEqual(protocol.contentDigest(case.answer.?), accepted.output.answer_digest);
            try std.testing.expectEqual(@as(?u64, if (std.mem.eql(u8, case.answer.?, "first")) 0 else 1), accepted.output.answer_item_ordinal);
        }
    }
}

test "completion gate saves which requirement failed at the completed event" {
    const message = "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"phase\":\"commentary\",\"content\":[{\"type\":\"output_text\",\"text\":\"a\"}]}";
    const final = "{\"type\":\"message\",\"id\":\"f\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"b\"}]}";
    const reasoning = "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"x\",\"summary\":[]}";
    const call = "{\"type\":\"function_call\",\"id\":\"c\",\"name\":\"bash\",\"call_id\":\"k\",\"arguments\":\"{}\"}";
    const done = "data: {\"type\":\"response.output_item.done\",\"output_index\":";
    const completed = "{\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}";
    const cases = [_]struct { anyerror, output_format.ModelOperationKind, []const u8 }{
        .{ error.UnfinishedProviderOutputItem, .assistant_response, done ++ "0,\"item\":" ++ message ++ "}\n\n" ++
            "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":" ++ call ++ "}\n\n" },
        .{ error.MissingProviderOutputItems, .assistant_response, ": keepalive\r\n\r\n" },
        .{ error.MultipleFinalAnswers, .assistant_response, done ++ "0,\"item\":" ++ final ++ "}\r\n\r\n" ++ done ++ "1,\"item\":" ++ final ++ "}\r\n\r\n" },
        .{ error.MissingAssistantAnswer, .assistant_response, done ++ "0,\"item\":" ++ reasoning ++ "}\n\n" },
        .{ error.MissingCompactionItem, .compaction, done ++ "0,\"item\":" ++ final ++ "}\n\n" },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |case| {
        const sse = try std.testing.allocator.print("{s}data: {s}\n\n", .{ case[2], completed });
        defer std.testing.allocator.free(sse);
        try std.testing.expectError(case[0], validateTestingOperation(&tmp, sse, 4096, case[1]));
        const rejection = testing_interpretation.rejected.location;
        try std.testing.expectEqual(.response, rejection.stage);
        try std.testing.expectEqual(@as(u64, std.mem.indexOf(u8, sse, completed).?), rejection.byte_offset);
        try std.testing.expectEqual(@as(?u64, null), rejection.output_index);
        try std.testing.expectEqualStrings("malformed_provider_output", failureCode(case[0]));
        var buffer: [512]u8 = undefined;
        var expected: [512]u8 = undefined;
        try std.testing.expectEqualStrings(
            try std.fmt.bufPrint(&expected, "{{\"reason\":\"{s}\",\"stage\":\"response\",\"byte_offset\":\"{d}\",\"output_index\":null}}", .{ @errorName(case[0]), rejection.byte_offset }),
            rejection.format(case[0], &buffer),
        );
    }
}

test "completion gate refuses a response status only after the items it carries pass" {
    const final = "{\"type\":\"message\",\"id\":\"f\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"b\"}]}";
    const done = "data: {\"type\":\"response.output_item.done\",\"output_index\":";
    const unfinished = "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"in_progress\",\"output\":[]}}\n\n";
    const cases = [_]struct { anyerror, []const u8 }{
        .{ error.UnsupportedResponseStatus, done ++ "0,\"item\":" ++ final ++ "}\n\n" },
        .{ error.MissingProviderOutputItems, ": keepalive\n\n" },
        .{ error.MultipleFinalAnswers, done ++ "0,\"item\":" ++ final ++ "}\n\n" ++ done ++ "1,\"item\":" ++ final ++ "}\n\n" },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (cases) |case| try std.testing.expectError(case[0], validateTestingSse(&tmp, case[1] ++ unfinished, 4096));
}

test "provider completion treats null usage as absent and rejects malformed optional evidence" {
    const done = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}}\n\n";
    const terminal = "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[]";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const absent = try validateTestingSse(&tmp, done ++ terminal ++ "}}\n\n", 4096);
    const nullable = try validateTestingSse(&tmp, done ++ terminal ++ ",\"usage\":null}}\n\n", 4096);
    try std.testing.expectEqual(absent.metadata_bytes, nullable.metadata_bytes);
    try std.testing.expectEqual(@as(u64, 2), nullable.output.answer_length);
    try std.testing.expectEqualSlices(u8, &protocol.contentDigest("ok"), &nullable.output.answer_digest);
    inline for (.{ ",\"usage\":[]", ",\"usage\":123", ",\"model\":123", ",\"model\":null,\"model\":\"other\"", ",\"usage\":null,\"usage\":{}" }) |suffix| {
        const bytes = done ++ terminal ++ suffix ++ "}}\n\n";
        if (validateTestingSse(&tmp, bytes, 4096)) |_| {
            return error.TestExpectedError;
        } else |err| {
            try std.testing.expectEqualStrings("malformed_provider_output", failureCode(err));
        }
    }
}

test "responses usage maps onto Rui's four counts" {
    const Usage = output_format.Usage;
    const cases = [_]struct { []const u8, ?Usage }{
        .{ "{\"input_tokens\":7,\"output_tokens\":11,\"total_tokens\":18}", .{ .uncached = 7, .cache_read = 0, .cache_write = 0, .output = 11 } },
        .{ "{\"input_tokens\":100,\"input_tokens_details\":{\"cached_tokens\":64},\"output_tokens\":5}", .{ .uncached = 36, .cache_read = 64, .cache_write = 0, .output = 5 } },
        .{ "{\"input_tokens\":9,\"input_tokens_details\":null,\"output_tokens\":0}", .{ .uncached = 9, .cache_read = 0, .cache_write = 0, .output = 0 } },
        .{ "{\"input_tokens\":9,\"input_tokens_details\":{},\"output_tokens\":1}", .{ .uncached = 9, .cache_read = 0, .cache_write = 0, .output = 1 } },
        .{ "{\"input_tokens\":9,\"input_tokens_details\":{\"cached_tokens\":9},\"output_tokens\":1}", .{ .uncached = 0, .cache_read = 9, .cache_write = 0, .output = 1 } },
        .{ "{\"total_tokens\":18}", null },
        .{ "{\"input_tokens\":7}", null },
        .{ "{\"input_tokens\":7,\"output_tokens\":1.5}", null },
        .{ "{\"input_tokens\":-7,\"output_tokens\":1}", null },
        .{ "{\"input_tokens\":9223372036854775808,\"output_tokens\":1}", null },
        .{ "{\"input_tokens\":1,\"input_tokens\":2,\"output_tokens\":0}", null },
        .{ "{\"input_tokens\":9,\"input_tokens_details\":{\"cached_tokens\":10},\"output_tokens\":1}", null },
        .{ "{\"input_tokens\":9,\"input_tokens_details\":[],\"output_tokens\":1}", null },
        .{ "{\"input_tokens\":9,\"input_tokens_details\":{\"cached_tokens\":null},\"output_tokens\":1}", null },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |case| {
        const file = try tmp.dir.createFile(std.testing.io, "usage", .{ .read = true, .truncate = true });
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, case[0]);
        try std.testing.expectEqual(case[1], try readUsageForTesting(std.testing.io, file, 0, case[0].len));
    }
}

test "responses usage distinguishes recorded counts from unusable summaries" {
    const cases = [_]struct { usage: []const u8, usable: bool }{
        .{ .usage = "{\"total_tokens\":1.5}", .usable = false },
        .{ .usage = "{\"total_tokens\":1}", .usable = false },
        .{ .usage = "{\"input_tokens\":1}", .usable = false },
        .{ .usage = "{\"output_tokens\":1}", .usable = false },
        .{ .usage = "{\"input_tokens\":1,\"output_tokens\":null}", .usable = false },
        .{ .usage = "{\"input_tokens\":null,\"output_tokens\":1}", .usable = false },
        .{ .usage = "{\"input_tokens\":1,\"output_tokens\":1.5}", .usable = false },
        .{ .usage = "{\"input_tokens\":1,\"output_tokens\":-1}", .usable = false },
        .{ .usage = "{\"input_tokens\":1,\"output_tokens\":9223372036854775808}", .usable = false },
        .{ .usage = "{\"input_tokens\":1,\"output_tokens\":0}", .usable = true },
        .{ .usage = "{\"input_tokens\":0,\"output_tokens\":1}", .usable = true },
        .{ .usage = "{\"total_tokens\":0,\"input_tokens\":99999}", .usable = false },
        .{ .usage = "{\"total_tokens\":1.5,\"input_tokens\":0,\"output_tokens\":0}", .usable = true },
        .{ .usage = "{\"input_tokens\":1,\"input_tokens\":2,\"output_tokens\":0}", .usable = false },
        .{ .usage = "{\"input_tokens\":0,\"output_tokens\":1,\"output_tokens\":2}", .usable = false },
        .{ .usage = "{\"input_tokens\":1,\"input_tokens\":null,\"output_tokens\":0}", .usable = false },
        .{ .usage = "{\"input_tokens\":null,\"input_tokens\":1,\"output_tokens\":0}", .usable = false },
        .{ .usage = "{\"input_tokens\":0,\"output_tokens\":1,\"output_tokens\":null}", .usable = false },
        .{ .usage = "{\"input_tokens\":0,\"output_tokens\":null,\"output_tokens\":1}", .usable = false },
        .{ .usage = "{\"input_tokens\":1.5,\"input_tokens\":1,\"output_tokens\":0}", .usable = false },
        .{ .usage = "{\"input_tokens\":0,\"output_tokens\":1,\"output_tokens\":1.5}", .usable = false },
        .{ .usage = "{\"input_tokens\":1,\"input_tokens\":1,\"output_tokens\":0}", .usable = false },
        .{ .usage = "{\"input_tokens\":0,\"output_tokens\":1,\"output_tokens\":1}", .usable = false },
        .{ .usage = "{\"input_tokens\":1,\"input_\\u0074okens\":2,\"output_tokens\":0}", .usable = false },
        .{ .usage = "{\"input_tokens\":0,\"output_tokens\":1,\"output_\\u0074okens\":2}", .usable = false },
        .{ .usage = "{\"input_tokens\":99999,\"input_tokens\":99999,\"output_tokens\":0}", .usable = false },
        .{ .usage = "{\"input_tokens\":0,\"output_tokens\":99999,\"output_tokens\":99999}", .usable = false },
        .{ .usage = "{\"total_tokens\":0,\"input_tokens\":99999,\"input_tokens\":null,\"output_tokens\":0}", .usable = false },
        .{ .usage = "{\"input_tokens\":0,\"output_tokens\":null,\"output_tokens\":99999,\"total_tokens\":0}", .usable = false },
        .{ .usage = "{\"input_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":1},\"output_tokens\":0}", .usable = true },
        .{ .usage = "{\"input_tokens\":1,\"input_tokens_details\":{\"cached_tokens\":2},\"output_tokens\":0}", .usable = false },
        .{ .usage = "{\"input_tokens\":0,\"details\":{\"input_tokens\":99999,\"output_tokens\":99999},\"output_tokens\":0}", .usable = true },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |case| {
        const file = try tmp.dir.createFile(std.testing.io, "usage", .{ .read = true, .truncate = true });
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, case.usage);
        try std.testing.expectEqual(case.usable, (try readUsageForTesting(std.testing.io, file, 0, case.usage.len)) != null);
    }
}

const Cut = enum { reasoning, text, cut_text, finished_call, cut_call };

fn cutReplyForTesting(out: *std.Io.Writer, codec: protocol.Codec, items: []const Cut) !void {
    switch (codec) {
        .@"anthropic-messages/1" => {
            try out.writeAll("data: " ++ messages_start ++ "\n\n");
            for (items, 0..) |item, index| {
                try out.print("data: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":", .{index});
                switch (item) {
                    .reasoning => try out.writeAll("{\"type\":\"thinking\",\"thinking\":\"\"}"),
                    .text, .cut_text => try out.writeAll("{\"type\":\"text\",\"text\":\"\"}"),
                    .finished_call, .cut_call => try out.print("{{\"type\":\"tool_use\",\"id\":\"t{d}\",\"name\":\"bash\",\"input\":{{}}}}", .{index}),
                }
                try out.print("}}\n\ndata: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":", .{index});
                try out.writeAll(switch (item) {
                    .reasoning => "{\"type\":\"signature_delta\",\"signature\":\"sig\"}",
                    .text, .cut_text => "{\"type\":\"text_delta\",\"text\":\"par\"}",
                    .finished_call => "{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}",
                    .cut_call => "{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"cmd\\\":\\\"ec\"}",
                });
                try out.print("}}\n\ndata: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{index});
            }
            try out.writeAll("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":1}}\n\ndata: " ++ messages_stop ++ "\n\n");
        },
        .@"openai-chat-completions/1" => {
            var calls: usize = 0;
            for (items) |item| {
                try out.writeAll("data: {\"id\":\"c\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{");
                switch (item) {
                    .reasoning => try out.writeAll("\"reasoning_content\":\"think\""),
                    .text, .cut_text => try out.writeAll("\"content\":\"par\""),
                    .finished_call, .cut_call => {
                        try out.print("\"tool_calls\":[{{\"index\":{d},\"id\":\"t{d}\",\"type\":\"function\",\"function\":{{\"name\":\"bash\",\"arguments\":\"{s}\"}}}}]", .{ calls, calls, if (item == .cut_call) "{\\\"cmd\\\":\\\"ec" else "{}" });
                        calls += 1;
                    },
                }
                try out.writeAll("}}]}\n\n");
            }
            try out.writeAll("data: {\"id\":\"c\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n");
        },
        else => {
            var buffer: [2048]u8 = undefined;
            var sent = std.Io.Writer.fixed(&buffer);
            for (items, 0..) |item, index| {
                if (index != 0) try sent.writeAll(",");
                const start = sent.end;
                switch (item) {
                    .reasoning => try sent.print("{{\"type\":\"reasoning\",\"id\":\"i{d}\",\"encrypted_content\":\"x\",\"summary\":[]}}", .{index}),
                    .text, .cut_text => try sent.print("{{\"type\":\"message\",\"id\":\"i{d}\",\"role\":\"assistant\",\"status\":\"{s}\",\"content\":[{{\"type\":\"output_text\",\"text\":\"par\"}}]}}", .{ index, if (item == .cut_text) "incomplete" else "completed" }),
                    .finished_call, .cut_call => try sent.print("{{\"type\":\"function_call\",\"id\":\"i{d}\",\"status\":\"{s}\",\"name\":\"bash\",\"call_id\":\"t{d}\",\"arguments\":\"{s}\"}}", .{ index, if (item == .cut_call) "incomplete" else "completed", index, if (item == .cut_call) "{\\\"cmd\\\":\\\"ec" else "{}" }),
                }
                try out.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{s}}}\n\n", .{ index, sent.buffered()[start..] });
            }
            try out.print("data: {{\"type\":\"response.incomplete\",\"response\":{{\"id\":\"r\",\"status\":\"incomplete\",\"incomplete_details\":{{\"reason\":\"max_output_tokens\"}},\"output\":[{s}]}}}}\n\n", .{sent.buffered()});
        },
    }
}

test "a reply at the length limit is accepted only as an assistant reply with a tool call, under every codec" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const codec_list = [_]protocol.Codec{ pinned, messages_codec, .@"openai-chat-completions/1" };
    const cases = [_]struct { items: []const Cut, calls: ?u64 }{
        .{ .items = &.{.cut_call}, .calls = 1 },
        .{ .items = &.{ .finished_call, .cut_call }, .calls = 2 },
        .{ .items = &.{ .text, .cut_call }, .calls = 1 },
        .{ .items = &.{ .finished_call, .cut_text }, .calls = 1 },
        .{ .items = &.{.cut_text}, .calls = null },
        .{ .items = &.{.reasoning}, .calls = null },
        .{ .items = &.{}, .calls = null },
    };
    for (codec_list) |codec| for (cases, 0..) |case, row| {
        errdefer std.debug.print("{t} row {d}\n", .{ codec, row });
        var sse: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer sse.deinit();
        try cutReplyForTesting(&sse.writer, codec, case.items);
        const result = validateTestingWire(&tmp, codec, sse.written(), 64 * 1024, .assistant_response);
        const calls = case.calls orelse {
            try std.testing.expectError(error.ProviderOutputLimit, result);
            continue;
        };
        const accepted = try result;
        try std.testing.expectEqual(codec_abi.Ending.length_limit, accepted.output.ending);
        try std.testing.expectEqual(calls, accepted.output.call_count);
    };
    try std.testing.expectEqualStrings("provider_output_limit", failureCode(error.ProviderOutputLimit));
    for (codec_list) |codec| {
        var sse: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer sse.deinit();
        try cutReplyForTesting(&sse.writer, codec, &.{.cut_text});
        try std.testing.expectError(error.ProviderOutputLimit, validateTestingWire(&tmp, codec, sse.written(), 64 * 1024, .compaction));
    }
}

test "a Chat Completions call cut before its first argument byte keeps no arguments" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sse = "data: {\"id\":\"c\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"t\",\"type\":\"function\",\"function\":{\"name\":\"bash\"}}]}}]}\n\n" ++
        "data: {\"id\":\"c\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n";
    const accepted = try validateTestingWire(&tmp, .@"openai-chat-completions/1", sse, 64 * 1024, .assistant_response);
    for (accepted.records[0..accepted.record_count]) |record| {
        if (record.tag == .arguments) return std.testing.expectEqual(@as(u64, 0), record.decoded_length);
    }
    return error.TestExpectedEqual;
}

test "a Responses length limit drops an item never finished, and only that ending admits a cut item" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const call = "{\"type\":\"function_call\",\"id\":\"f\",\"status\":\"completed\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{}\"}";
    const cut = "{\"type\":\"function_call\",\"id\":\"f\",\"status\":\"incomplete\",\"name\":\"bash\",\"call_id\":\"c\",\"arguments\":\"{\"}";
    const unfinished = "{\"type\":\"message\",\"id\":\"m\"}";
    const done = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":";
    const added = "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":" ++ unfinished ++ "}\n\n";
    const limited = "data: {\"type\":\"response.incomplete\",\"response\":{\"id\":\"r\",\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"},\"output\":[";
    const dropped = try validateTestingSse(&tmp, done ++ call ++ "}\n\n" ++ added ++ limited ++ call ++ "," ++ unfinished ++ "]}}\n\n", 64 * 1024);
    try std.testing.expectEqual(@as(u64, 1), dropped.output.item_count);
    const completed = "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[" ++ cut ++ "]}}\n\n";
    try std.testing.expectError(error.ContradictoryProviderOutput, validateTestingSse(&tmp, done ++ cut ++ "}\n\n" ++ completed, 64 * 1024));
    const filtered = "data: {\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"content_filter\"}}}\n\n";
    try std.testing.expectError(error.IncompleteProviderOutput, validateTestingSse(&tmp, done ++ call ++ "}\n\n" ++ filtered, 64 * 1024));
    const cut_reasoning = "{\"type\":\"reasoning\",\"id\":\"r\",\"status\":\"incomplete\",\"encrypted_content\":\"x\",\"summary\":[]}";
    try std.testing.expectError(error.UnsupportedItemStatus, validateTestingSse(&tmp, done ++ cut_reasoning ++ "}\n\n", 64 * 1024));
}

test "context overflow and a reasoning deadline require the exact provider word over SSE" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const failures = [_][]const u8{
        "{\"type\":\"error\",\"code\":\"context_length_exceeded\"}",
        "{\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"context_length_exceeded\"}}}",
        "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"context_length_exceeded\"}}}",
    };
    for (failures) |failure| {
        const sse = try std.testing.allocator.print("data: {s}\n\n", .{failure});
        defer std.testing.allocator.free(sse);
        try std.testing.expectError(error.ContextOverflow, validateTestingSse(&tmp, sse, 4096));
    }
    const lookalikes = [_]struct { anyerror, []const u8 }{
        .{ error.TemporaryProviderFailure, "{\"type\":\"error\",\"code\":\"context_length_exceeded_extra\"}" },
        .{ error.TemporaryProviderFailure, "{\"type\":\"error\",\"message\":\"context_length_exceeded\"}" },
        .{ error.TemporaryProviderFailure, "{\"type\":\"error\",\"code\":\"other\",\"error\":{\"code\":\"context_length_exceeded\"}}" },
        .{ error.IncompleteProviderOutput, "{\"type\":\"response.failed\",\"response\":{\"status\":\"completed\",\"error\":{\"code\":\"context_length_exceeded\"}}}" },
        .{ error.TemporaryProviderFailure, "{\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"message\":\"context_length_exceeded\"}}}" },
        .{ error.ProviderOutputLimit, "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}" },
        .{ error.ReasoningDeadlineExceeded, "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"reasoning_deadline_exceeded\"}}}" },
        .{ error.IncompleteProviderOutput, "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"reasoning_deadline_exceeded_later\"}}}" },
        .{ error.DuplicateJsonField, "{\"type\":\"error\",\"code\":\"context_length_exceeded\",\"code\":\"other\"}" },
    };
    for (lookalikes) |case| {
        const sse = try std.testing.allocator.print("data: {s}\n\n", .{case[1]});
        defer std.testing.allocator.free(sse);
        try std.testing.expectError(case[0], validateTestingSse(&tmp, sse, 4096));
    }
}

const messages_codec: protocol.Codec = .@"anthropic-messages/1";

fn messagesData(comptime event: []const u8) []const u8 {
    return "data: " ++ event ++ "\n\n";
}

const messages_stop = "{\"type\":\"message_stop\"}";
const messages_recorded = messagesData("{\"type\":\"message_start\",\"message\":{\"id\":\"msg_01\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-x\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":10,\"cache_creation_input_tokens\":2,\"cache_read_input_tokens\":3,\"output_tokens\":1}}}") ++
    messagesData("{\"type\":\"ping\"}") ++
    messagesData("{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}") ++
    messagesData("{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"Plan.\"}}") ++
    messagesData("{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig\"}}") ++
    messagesData("{\"type\":\"content_block_stop\",\"index\":0}") ++
    messagesData("{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}") ++
    messagesData("{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}") ++
    messagesData("{\"type\":\"content_block_stop\",\"index\":1}") ++
    messagesData("{\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"lookup\",\"input\":{}}}") ++
    messagesData("{\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"q\\\":\"}}") ++
    messagesData("{\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"1}\"}}") ++
    messagesData("{\"type\":\"content_block_stop\",\"index\":2}") ++
    messagesData("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":42}}") ++
    messagesData(messages_stop);

const messages_cut_in_block = messagesData("{\"type\":\"message_start\",\"message\":{\"id\":\"msg_01\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-x\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}") ++
    messagesData("{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}") ++
    messagesData("{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}");

const messages_start = "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-x\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":10,\"cache_creation_input_tokens\":2,\"cache_read_input_tokens\":3,\"output_tokens\":1}}}";
const messages_text_start = "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}";
const messages_text_stop = "{\"type\":\"content_block_stop\",\"index\":0}";

fn messagesStream(comptime events: []const []const u8) []const u8 {
    return comptime blk: {
        var stream: []const u8 = "";
        for (events) |event| stream = stream ++ "data: " ++ event ++ "\n\n";
        break :blk stream;
    };
}

test "a blockless end_turn yields one empty answer and usage across SSE line breaks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ "", "\ndata: " }) |split| {
        const wire = messagesStream(&.{
            "{\"type\":\"message_start\"," ++ split ++ "\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-x\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}",
            "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":1}}",
            messages_stop,
        });
        const accepted = try validateTestingWire(&tmp, messages_codec, wire, 64 * 1024, .assistant_response);
        try std.testing.expectEqual(@as(?u64, 0), accepted.output.answer_item_ordinal);
        try std.testing.expectEqual(@as(u64, 0), accepted.output.answer_length);
        try std.testing.expectEqualStrings("item message {\"type\":\"text\"}\n", accepted.items());
        try std.testing.expectEqual(output_format.Usage{ .uncached = 10, .cache_read = 0, .cache_write = 0, .output = 1 }, accepted.usage.?);
    }
}

test "anthropic-messages/1 interprets the recorded stream to its items, call, answer and usage" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingWire(&tmp, messages_codec, messages_recorded, 64 * 1024, .assistant_response);
    try std.testing.expectEqual(@as(u64, 3), accepted.output.item_count);
    try std.testing.expectEqual(@as(u64, 1), accepted.output.call_count);
    try std.testing.expectEqual(@as(u64, "Hi".len), accepted.output.answer_length);
    try std.testing.expectEqual(protocol.contentDigest("Hi"), accepted.output.answer_digest);
    try std.testing.expectEqualStrings("msg_01", accepted.output.evidence.response_id.slice());
    try std.testing.expectEqualStrings("claude-x", accepted.output.evidence.served_model.slice());
    const usage = accepted.usage orelse return error.MissingUsage;
    try std.testing.expectEqual(@as(u64, 42), usage.output);
    try std.testing.expectEqual(@as(u64, 3), usage.cache_read);
    try std.testing.expectEqual(@as(u64, 2), usage.cache_write);
    try std.testing.expect(std.mem.indexOf(u8, accepted.items(), "item reasoning ") != null);
    try std.testing.expect(std.mem.indexOf(u8, accepted.items(), "item message ") != null);
    try std.testing.expect(std.mem.indexOf(u8, accepted.items(), "item function_call ") != null);
    try std.testing.expect(std.mem.indexOf(u8, accepted.items(), "\"input_json\":\"{\\\"q\\\":1}\"") != null);
}

test "MSG-1 a text stream assembles one message item and one completed answer with its counts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        "{\"type\":\"ping\"}",
        messages_text_start,
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hel\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"lo \\\"\\u00e9\\\"\\n\"}}",
        messages_text_stop,
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":7}}",
        "{\"type\":\"message_stop\"}",
    }), 64 * 1024, .assistant_response);
    try std.testing.expectEqualStrings("item message {\"type\":\"text\",\"text\":\"Hello \\\"\\u00e9\\\"\\n\"}\n", accepted.items());
    try std.testing.expectEqualStrings("msg_1", accepted.output.evidence.response_id.slice());
    try std.testing.expectEqualStrings("claude-x", accepted.output.evidence.served_model.slice());
    const usage = accepted.usage orelse return error.MissingUsage;
    try std.testing.expectEqual(@as(u64, 10), usage.uncached);
    try std.testing.expectEqual(@as(u64, 3), usage.cache_read);
    try std.testing.expectEqual(@as(u64, 2), usage.cache_write);
    try std.testing.expectEqual(@as(u64, 7), usage.output);
}

test "MSG-2 thinking keeps its text and signature, and tool calls keep id, name and argument JSON" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"pl\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"an\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig==\"}}",
        "{\"type\":\"content_block_stop\",\"index\":0}",
        "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"bash\",\"input\":{}}}",
        "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"command\\\":\"}}",
        "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"ls\\\"}\"}}",
        "{\"type\":\"content_block_stop\",\"index\":1}",
        "{\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_2\",\"name\":\"read\",\"input\":{}}}",
        "{\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\"}}",
        "{\"type\":\"content_block_stop\",\"index\":2}",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":9}}",
        "{\"type\":\"message_stop\"}",
    }), 64 * 1024, .assistant_response);
    try std.testing.expectEqualStrings(
        "item reasoning {\"type\":\"thinking\",\"thinking\":\"plan\",\"signature\":\"sig==\"}\n" ++
            "item function_call {\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"bash\",\"input_json\":\"{\\\"command\\\":\\\"ls\\\"}\"}\n" ++
            "item function_call {\"type\":\"tool_use\",\"id\":\"toolu_2\",\"name\":\"read\",\"input_json\":\"{}\"}\n",
        accepted.items(),
    );
    try std.testing.expectEqual(@as(u64, 2), accepted.output.call_count);
    try std.testing.expectEqual(@as(u64, 9), (accepted.usage orelse return error.MissingUsage).output);
}

test "MSG-3 a redacted thinking block is copied whole, and a refusal names its category and explanation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"redacted_thinking\",\"data\":\"opaque\"}}",
        "{\"type\":\"content_block_stop\",\"index\":0}",
        "{\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
        "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}",
        "{\"type\":\"content_block_stop\",\"index\":1}",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":1}}",
        "{\"type\":\"message_stop\"}",
    }), 64 * 1024, .assistant_response);
    try std.testing.expectEqualStrings("item reasoning {\"type\":\"redacted_thinking\",\"data\":\"opaque\"}\nitem message {\"type\":\"text\",\"text\":\"ok\"}\n", accepted.items());
    const refusal = comptime messagesStream(&.{
        messages_start,
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"redacted_thinking\",\"data\":\"opaque\"}}",
        "{\"type\":\"content_block_stop\",\"index\":0}",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"type\":\"refusal\",\"category\":\"cyber\",\"explanation\":\"no\"}},\"usage\":{\"output_tokens\":1}}",
    });
    const cases = [_]struct { update: []const u8, report: []const u8 }{
        .{ .update = "", .report = "cyber: no" },
        .{ .update = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\"},\"usage\":{\"output_tokens\":2}}\n\n", .report = "cyber: no" },
        .{ .update = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"category\":\"other\"}}}\n\n", .report = "other: no" },
        .{ .update = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"explanation\":\"blocked\"}}}\n\n", .report = "cyber: blocked" },
        .{ .update = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"category\":\"other\",\"explanation\":null}}}\n\n", .report = "other" },
        .{ .update = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_details\":{\"category\":null}}}\n\n", .report = "no" },
    };
    inline for (cases) |case| {
        const wire = refusal ++ case.update ++ comptime messagesData(messages_stop);
        try std.testing.expectError(error.PermanentProviderFailure, validateTestingWire(&tmp, messages_codec, wire, 64 * 1024, .assistant_response));
        try std.testing.expectEqual(@as(?transport_policy.Refusal, .policy), testingProviderFailure().refusal);
        try expectReport(case.report, &testingProviderFailure().report);
    }
}

test "MSG-4 the stop reasons that end without an answer name their failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.ProviderOutputLimit, validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":1}}",
        "{\"type\":\"message_stop\"}",
    }), 64 * 1024, .assistant_response));
    try std.testing.expectError(error.ContextOverflow, validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"model_context_window_exceeded\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":1}}",
        "{\"type\":\"message_stop\"}",
    }), 64 * 1024, .assistant_response));
    try std.testing.expectError(error.TemporaryProviderFailure, validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"schema_enforcement_failed\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":1}}",
        "{\"type\":\"message_stop\"}",
    }), 64 * 1024, .assistant_response));
    try std.testing.expectEqual(@as(?transport_policy.Refusal, null), testingProviderFailure().refusal);
    try expectReport("schema_enforcement_failed", &testingProviderFailure().report);
    for ([_][]const u8{ "pause_turn", "stop_sequence", "none", "other" }) |stop_reason| {
        var delta_buffer: [256]u8 = undefined;
        const delta = try std.fmt.bufPrint(&delta_buffer, "{{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\",\"stop_sequence\":null}},\"usage\":{{\"output_tokens\":1}}}}", .{stop_reason});
        const stream = try std.fmt.allocPrint(std.testing.allocator, "data: {s}\n\ndata: {s}\n\ndata: {{\"type\":\"message_stop\"}}\n\n", .{ messages_start, delta });
        defer std.testing.allocator.free(stream);
        try std.testing.expectError(error.UnsupportedResponseStatus, validateTestingWire(&tmp, messages_codec, stream, 64 * 1024, .assistant_response));
    }
}

test "MSG-5 an error event between blocks is one whole failure, classified by its error type" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.TemporaryProviderFailure, validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}",
    }), 64 * 1024, .assistant_response));
    try std.testing.expectError(error.ContextOverflow, validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 200000 tokens\"}}",
    }), 64 * 1024, .assistant_response));
}

test "MSG-6 ping and an unknown event type add nothing, and a block delta without its block is a contradiction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.ContradictoryProviderOutput, validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        "{\"type\":\"ping\"}",
        "{\"type\":\"future_event\",\"x\":[1,{\"y\":null}]}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"early\"}}",
    }), 64 * 1024, .assistant_response));
}

test "MSG-7 an order violation, an unknown block and a citation each keep their reason, inside a block or not" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.InvalidProviderIndex, validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        messages_text_start,
        "{\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\"}}",
        messages_text_stop,
    }), 64 * 1024, .assistant_response));
    try std.testing.expectError(error.UnsupportedContentBlock, validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"s\",\"name\":\"web_search\"}}",
    }), 64 * 1024, .assistant_response));
    try std.testing.expectError(error.UnsupportedAnnotation, validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        messages_text_start,
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"citations_delta\",\"citation\":{}}}",
    }), 64 * 1024, .assistant_response));
}

test "MSG-8 a message id longer than the Stream keeps is a provider value fault" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const long_id = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try std.testing.expectError(error.ProviderValueTooLong, validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        "{\"type\":\"message_start\",\"message\":{\"id\":\"" ++ long_id ++ "\",\"model\":\"m\",\"usage\":{}}}",
    }), 64 * 1024, .assistant_response));
}

test "MSG-9 a stream ends incomplete before message_stop, and a cut inside a block is a closed connection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.IncompleteProviderOutput, validateTestingWire(&tmp, messages_codec, messagesStream(&.{messages_start}), 64 * 1024, .assistant_response));
    try std.testing.expectError(error.IncompleteProviderOutput, validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}",
    }), 64 * 1024, .assistant_response));
    try std.testing.expectError(error.ProviderConnectionClosed, validateTestingWire(&tmp, messages_codec, messagesStream(&.{
        messages_start,
        messages_text_start,
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"cut\"}}",
    }), 64 * 1024, .assistant_response));
}

test "anthropic-messages/1 names each broken stream by its reason" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.ProviderConnectionClosed, validateTestingWire(&tmp, messages_codec, messages_cut_in_block, 64 * 1024, .assistant_response));
    const before_stop = messages_recorded[0 .. messages_recorded.len - messagesData(messages_stop).len];
    try std.testing.expectError(error.IncompleteProviderOutput, validateTestingWire(&tmp, messages_codec, before_stop, 64 * 1024, .assistant_response));
    const multi_line = comptime messagesData("{\"type\":\"message_start\",\"message\":{\"id\":\"msg_01\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-x\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}") ++
        messagesData("{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}") ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\n" ++
        "data: \"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}\n\n";
    try std.testing.expectError(error.UnsupportedNormalizedLayout, validateTestingWire(&tmp, messages_codec, multi_line, 64 * 1024, .assistant_response));
}

test "anthropic-messages/1 overloaded_error is a temporary provider failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const overloaded = messagesData("{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}");
    try std.testing.expectError(error.TemporaryProviderFailure, validateTestingWire(&tmp, messages_codec, overloaded, 64 * 1024, .assistant_response));
}

test "anthropic-messages/1 an error inside an open block is classified as between blocks, and its data moves whole" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const open_block = comptime messagesData(messages_start) ++ messagesData(messages_text_start) ++ messagesData("{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}");
    const single = comptime open_block ++ messagesData("{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}");
    try std.testing.expectError(error.TemporaryProviderFailure, validateTestingWire(&tmp, messages_codec, single, 64 * 1024, .assistant_response));
    try expectReport("overloaded_error: Overloaded", &testingProviderFailure().report);
    const multi = comptime open_block ++ "data: {\"type\":\"error\",\n" ++ "data: \"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n";
    try std.testing.expectError(error.TemporaryProviderFailure, validateTestingWire(&tmp, messages_codec, multi, 64 * 1024, .assistant_response));
    try expectReport("overloaded_error: Overloaded", &testingProviderFailure().report);
    const staged_violation = comptime open_block ++ "data: {\"type\":\"content_block_delta\",\"index\":1,\n" ++ "data: \"delta\":{\"type\":\"text_delta\",\"text\":\"x\"}}\n\n";
    try std.testing.expectError(error.InvalidProviderIndex, validateTestingWire(&tmp, messages_codec, staged_violation, 64 * 1024, .assistant_response));
}

const chat_codec: protocol.Codec = .@"openai-chat-completions/1";

fn chatChunk(comptime delta: []const u8, comptime finish_reason: []const u8) []const u8 {
    return "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"created\":1,\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":" ++ delta ++ ",\"logprobs\":null,\"finish_reason\":" ++ finish_reason ++ "}],\"usage\":null}\n\n";
}

const chat_recorded = chatChunk("{\"role\":\"assistant\",\"content\":\"\",\"refusal\":null}", "null") ++
    chatChunk("{\"content\":\"Look\"}", "null") ++
    chatChunk("{\"content\":\"ing.\"}", "null") ++
    chatChunk("{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"\"}}]}", "null") ++
    chatChunk("{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"q\\\":\"}}]}", "null") ++
    chatChunk("{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"1}\"}},{\"index\":1,\"id\":\"call_2\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}", "null") ++
    chatChunk("{}", "\"tool_calls\"") ++
    "data: {\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"created\":1,\"model\":\"m\",\"choices\":[],\"usage\":{\"prompt_tokens\":20,\"completion_tokens\":9,\"total_tokens\":29,\"prompt_tokens_details\":{\"cached_tokens\":6}}}\n\n" ++
    "data: [DONE]\n\n";

test "openai-chat-completions/1 interprets the recorded stream to its items, calls, answer and usage" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingWire(&tmp, chat_codec, chat_recorded, 64 * 1024, .assistant_response);
    try std.testing.expectEqualStrings(
        "item message {\"type\":\"text\",\"text\":\"Looking.\"}\n" ++
            "item function_call {\"type\":\"function_call\",\"id\":\"call_1\",\"name\":\"lookup\",\"arguments\":\"{\\\"q\\\":1}\"}\n" ++
            "item function_call {\"type\":\"function_call\",\"id\":\"call_2\",\"name\":\"read\",\"arguments\":\"{}\"}\n",
        accepted.items(),
    );
    try std.testing.expectEqual(@as(u64, 3), accepted.output.item_count);
    try std.testing.expectEqual(@as(u64, 2), accepted.output.call_count);
    try std.testing.expectEqual(protocol.contentDigest("Looking."), accepted.output.answer_digest);
    try std.testing.expectEqualStrings("chatcmpl-1", accepted.output.evidence.response_id.slice());
    try std.testing.expectEqualStrings("m", accepted.output.evidence.served_model.slice());
    const usage = accepted.usage orelse return error.MissingUsage;
    try std.testing.expectEqual(@as(u64, 14), usage.uncached);
    try std.testing.expectEqual(@as(u64, 6), usage.cache_read);
    try std.testing.expectEqual(@as(u64, 0), usage.cache_write);
    try std.testing.expectEqual(@as(u64, 9), usage.output);
}

const ChatCalls = struct {
    const a = chatChunk("{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"type\":\"function\",\"function\":{\"name\":\"f\",\"arguments\":\"{\"}}]}", "null");
    const b = chatChunk("{\"tool_calls\":[{\"index\":1,\"id\":\"b\",\"type\":\"function\",\"function\":{\"name\":\"g\",\"arguments\":\"{\"}}]}", "null");
    const left = chatChunk("{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"}\"}}]}", "null");
    const right = chatChunk("{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"}\"}}]}", "null");
    const text = chatChunk("{\"content\":\"x\"}", "null");
    const end = chatChunk("{}", "\"tool_calls\"") ++ "data: [DONE]\n\n";
};

test "openai-chat-completions/1 preserves exact calls, text, usage and metadata across interleaving" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = ChatCalls;
    const field = comptime chatChunk("{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"q\\\":\"}}]}", "null");
    const value = comptime chatChunk("{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"f\",\"arguments\":\"1}\"}}]}", "null");
    const both = comptime chatChunk("{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\"}\"}},{\"index\":0,\"function\":{\"arguments\":\"1}\"}}]}", "null");
    const tail = comptime c.text ++ chatChunk("{}", "\"tool_calls\"") ++ "data: {\"id\":\"chatcmpl-1\",\"model\":\"m\",\"choices\":[],\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":2}}\n\ndata: [DONE]\n\n";
    const ordered = try validateTestingWire(&tmp, chat_codec, c.text ++ c.a ++ field ++ value ++ c.b ++ c.right ++ tail, 65536, .assistant_response);
    try std.testing.expectEqual(@as(u64, 2), ordered.output.call_count);
    for ([_][]const u8{
        c.text ++ c.a ++ c.b ++ field ++ value ++ c.right ++ tail,
        c.text ++ c.a ++ field ++ c.b ++ c.right ++ value ++ tail,
        c.text ++ c.a ++ c.b ++ field ++ both ++ tail,
    }) |wire| {
        const result = try validateTestingWire(&tmp, chat_codec, wire, ordered.metadata_bytes, .assistant_response);
        try std.testing.expectEqualStrings(ordered.items(), result.items());
        try std.testing.expectEqual(ordered.metadata_bytes, result.metadata_bytes);
        try std.testing.expectEqual(ordered.output.item_count, result.output.item_count);
        try std.testing.expectEqual(ordered.output.call_count, result.output.call_count);
        try std.testing.expectEqual(ordered.output.answer_digest, result.output.answer_digest);
        try std.testing.expectEqual(ordered.usage.?, result.usage.?);
    }
}

test "openai-chat-completions/1 interleaved calls keep missing arguments empty only on the call cut short" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = ChatCalls;
    const missing = comptime chatChunk("{\"tool_calls\":[{\"index\":1,\"id\":\"b\",\"type\":\"function\",\"function\":{\"name\":\"g\"}}]}", "null");
    const explicit = comptime chatChunk("{\"tool_calls\":[{\"index\":1,\"id\":\"b\",\"type\":\"function\",\"function\":{\"name\":\"g\",\"arguments\":\"{}\"}}]}", "null");
    const length = comptime chatChunk("{}", "\"length\"") ++ "data: [DONE]\n\n";
    const stop = comptime chatChunk("{}", "\"stop\"") ++ "data: [DONE]\n\n";
    const third = comptime chatChunk("{\"tool_calls\":[{\"index\":2,\"id\":\"c\",\"function\":{\"name\":\"h\"}}]}", "null");
    inline for (.{ length, stop, c.end, third ++ length, c.text ++ length }) |tail| {
        inline for (.{ missing, explicit }) |second| {
            const ordered = try validateTestingWire(&tmp, chat_codec, c.a ++ c.left ++ second ++ tail, 65536, .assistant_response);
            const interleaved = try validateTestingWire(&tmp, chat_codec, c.a ++ second ++ c.left ++ tail, 65536, .assistant_response);
            try std.testing.expectEqual(ordered.output.ending, interleaved.output.ending);
            try std.testing.expectEqualStrings(ordered.items(), interleaved.items());
        }
    }
}

test "Chat quota errors preserve the provider reset and report over HTTP and streams" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{
        .{ "", @as(?u64, null) },
        .{ ",\"resets_at\":1800000123", @as(?u64, 1_800_000_123) },
        .{ ",\"resets_at\":0", @as(?u64, 0) },
        .{ ",\"resets_at\":18446744073709551615", @as(?u64, std.math.maxInt(u64)) },
    }) |case| {
        const body = "{\"error\":{\"code\":\"usage_limit_reached\",\"message\":\"Out.\"" ++ case[0] ++ "}}";
        const expected: transport_policy.Quota = .{ .refusal = .quota, .resets_at = case[1] };
        var http: Classified = undefined;
        try classifyForTesting(&tmp, chat_codec, body, body.len, 429, &http);
        try std.testing.expectEqual(expected, http.response.quota);
        try expectReport("usage_limit_reached: Out.", &http.failure.report);

        try std.testing.expectError(error.PermanentProviderFailure, validateTestingWire(&tmp, chat_codec, "data: " ++ body ++ "\n\n", 65536, .assistant_response));
        const rejected = testing_interpretation.rejected;
        try std.testing.expectEqualStrings("provider_quota", rejected.code);
        try expectReport("usage_limit_reached: Out.", &testingProviderFailure().report);
        var buffer: [512]u8 = undefined;
        const saved = rejected.format(&buffer);
        if (case[1] != null) {
            try std.testing.expectEqual(expected, transport_policy.Quota.parse(saved));
        } else {
            var location: [512]u8 = undefined;
            const at: Rejection = .{ .stage = .event, .byte_offset = "data: ".len };
            try std.testing.expectEqualStrings(at.format(error.PermanentProviderFailure, &location), saved);
        }
    }
}

test "openai-chat-completions/1 interleaved calls preserve provider failures and their location" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = ChatCalls;
    const ordered = c.a ++ c.left ++ c.b ++ c.right;
    const interleaved = c.a ++ c.b ++ c.left ++ c.right;
    const busy = "data: {\"error\":{\"message\":\"busy\",\"type\":\"server_error\",\"code\":null}}\n\n";
    const overflow = "data: {\"error\":{\"message\":\"Too long.\",\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\"}}\n\n";
    const quota = "data: {\"error\":{\"message\":\"Quota.\",\"type\":\"invalid_request_error\",\"code\":\"insufficient_quota\"}}\n\n";
    const one_call = 5 * output_format.output_metadata_record_bytes;
    const finish = comptime chatChunk("{}", "\"tool_calls\"");
    inline for (.{ c.text, finish }) |boundary| {
        try std.testing.expectError(error.MetadataScratchExhausted, validateTestingWire(&tmp, chat_codec, ordered ++ boundary ++ busy, one_call, .assistant_response));
        try std.testing.expectError(error.MetadataScratchExhausted, validateTestingWire(&tmp, chat_codec, interleaved ++ boundary ++ busy, one_call, .assistant_response));
    }
    inline for (.{ busy, overflow, quota }, .{ error.TemporaryProviderFailure, error.ContextOverflow, error.PermanentProviderFailure }) |failure, reason| {
        for ([_]u64{ 65536, one_call }) |limit| {
            try std.testing.expectError(reason, validateTestingWire(&tmp, chat_codec, ordered ++ failure, limit, .assistant_response));
            const expected = testing_interpretation.rejected;
            const provider = testingProviderFailure().*;
            try std.testing.expectError(reason, validateTestingWire(&tmp, chat_codec, interleaved ++ failure, limit, .assistant_response));
            const actual = testing_interpretation.rejected;
            try std.testing.expectEqual(expected.kind, actual.kind);
            try std.testing.expectEqualStrings(expected.code, actual.code);
            try std.testing.expectEqual(expected.location, actual.location);
            try std.testing.expectEqual(interleaved.len + "data: ".len, actual.location.byte_offset);
            try std.testing.expectEqual(provider.refusal, testingProviderFailure().refusal);
            var buffer: [outcome_code.max_report_bytes]u8 = undefined;
            try expectReport(provider.report.joined(&buffer), &testingProviderFailure().report);
        }
    }
    try std.testing.expectError(error.InvalidProviderIndex, validateTestingWire(&tmp, chat_codec, interleaved, 65536, .assistant_response));
    try std.testing.expectError(error.InvalidProviderIndex, validateTestingWire(&tmp, chat_codec, c.b ++ c.a ++ busy, 65536, .assistant_response));
}

test "openai-chat-completions/1 rejects ambiguous identities, gap fills and returns across boundaries" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = ChatCalls;
    const third = comptime chatChunk("{\"tool_calls\":[{\"index\":2,\"id\":\"c\",\"function\":{\"name\":\"h\",\"arguments\":\"{}\"}}]}", "null");
    const wrong_type = comptime chatChunk("{\"tool_calls\":[{\"index\":0,\"type\":\"other\",\"function\":{\"arguments\":\"}\"}}]}", "null");
    const repeated_function = comptime chatChunk("{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"f\"},\"function\":{\"arguments\":\"}\"}}]}", "null");
    const wrong_id = comptime chatChunk("{\"tool_calls\":[{\"index\":0,\"id\":\"x\",\"function\":{\"arguments\":\"}\"}}]}", "null");
    const wrong_name = comptime chatChunk("{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"g\",\"arguments\":\"}\"}}]}", "null");
    const duplicate = comptime chatChunk("{\"tool_calls\":[{\"index\":1,\"id\":\"a\",\"function\":{\"name\":\"g\"}}]}", "null");
    const refusal = comptime chatChunk("{\"refusal\":\"no\"}", "null");
    for ([_][]const u8{
        c.b ++ c.a ++ c.left ++ c.right ++ c.end,
        c.a ++ third ++ c.b ++ c.left ++ c.right ++ c.end,
        c.a ++ c.b ++ wrong_type ++ c.right ++ c.end,
        c.a ++ c.b ++ repeated_function ++ c.right ++ c.end,
        c.a ++ c.b ++ wrong_id ++ c.right ++ c.end,
        c.a ++ c.b ++ wrong_name ++ c.right ++ c.end,
        c.a ++ duplicate ++ c.left ++ c.end,
        c.a ++ c.b ++ c.text ++ c.left ++ c.right ++ c.end,
        c.a ++ c.b ++ refusal ++ c.left ++ c.right ++ c.end,
        c.a ++ c.b ++ c.left ++ c.right ++ c.text ++ c.a ++ c.end,
        c.a ++ c.b ++ c.left,
    }) |wire| try std.testing.expectError(error.InvalidProviderIndex, validateTestingWire(&tmp, chat_codec, wire, 65536, .assistant_response));
    try std.testing.expectError(error.ProviderConnectionClosed, validateTestingWire(&tmp, chat_codec, c.a ++ c.b, 65536, .assistant_response));
    const gap = try validateTestingWire(&tmp, chat_codec, c.a ++ third ++ c.left ++ c.end, 65536, .assistant_response);
    try std.testing.expectEqual(@as(u64, 2), gap.output.call_count);
}

test "openai-chat-completions/1 reuses charged scratch and clears pending metadata on retry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = ChatCalls;
    const raw = c.a ++ c.b ++ c.left ++ c.right ++ c.end;
    const sequential = try validateTestingWire(&tmp, chat_codec, c.a ++ c.left ++ c.b ++ c.right ++ c.end, 65536, .assistant_response);
    const source = try testingObject(&tmp, raw);
    defer source.file.close(std.testing.io);
    var root_buffer: [protocol.max_store_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    for ([_]u64{ 0, 1 }) |shortfall| {
        var used: std.atomic.Value(u64) = .init(raw.len);
        const limit = raw.len + sequential.metadata_bytes + sequential.output.source_length - shortfall;
        const budget = ScratchBudget{ .used = &used, .limit = limit };
        var retained: ?named_scratch.Owner = null;
        {
            var metadata = try output_format.OutputMetadataWriter.init(std.testing.io, root, "metadata", budget, .{}, &retained);
            defer metadata.deinit();
            var data: EventData = undefined;
            try data.init(std.testing.io, root, "response-9-1.tmp", budget, false, &retained);
            defer data.deinit();
            const result = validate(source.file, raw.len, &metadata, &data, chat_codec, .assistant_response);
            if (shortfall == 0) {
                try std.testing.expectEqual(sequential.output.source_length, (try result).source_length);
                try std.testing.expectEqual(limit, used.load(.acquire));
            } else try std.testing.expectError(error.EventDataScratchExhausted, result);
        }
        try std.testing.expectEqual(@as(u64, raw.len), used.load(.acquire));
    }
}

test "openai-chat-completions/1 tiny fragments preserve sequential capacity and exact argument bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const c = ChatCalls;
    const x = comptime chatChunk("{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\" \"}}]}", "null");
    const y = comptime chatChunk("{\"tool_calls\":[{\"index\":1,\"function\":{\"arguments\":\" \"}}]}", "null");
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(std.testing.allocator);
    for ([_]usize{ 1800, 8192 }) |count| {
        var ordered: TestingValidation = undefined;
        for ([_]bool{ false, true }) |alternating| {
            wire.clearRetainingCapacity();
            try wire.appendSlice(std.testing.allocator, if (alternating) c.a ++ c.b else c.a);
            for (0..count) |_| try wire.appendSlice(std.testing.allocator, if (alternating) x ++ y else x);
            try wire.appendSlice(std.testing.allocator, c.left);
            if (!alternating) {
                try wire.appendSlice(std.testing.allocator, c.b);
                for (0..count) |_| try wire.appendSlice(std.testing.allocator, y);
            }
            try wire.appendSlice(std.testing.allocator, c.right ++ c.end);
            const result = try validateTestingWire(&tmp, chat_codec, wire.items, 65536, .assistant_response);
            if (!alternating) {
                ordered = result;
                continue;
            }
            try std.testing.expectEqual(ordered.first_item.content_digest, result.first_item.content_digest);
            try std.testing.expectEqual(ordered.output.source_length, result.output.source_length);
            try std.testing.expectEqual(@as(u64, 2), result.output.call_count);
            if (count == 1800) {
                try std.testing.expect(ordered.items().len > 3600);
                try std.testing.expectEqualStrings(ordered.items(), result.items());
            }
        }
    }
}

fn chatTestGroup(wire: *std.ArrayList(u8), start: usize, count: usize, overlap: bool) !void {
    for (start..start + count) |i| {
        try wire.print(std.testing.allocator, "data: {{\"id\":\"c\",\"model\":\"m\",\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":{d},\"id\":\"c{d}\",\"function\":{{\"name\":\"f\",\"arguments\":\"{s}\"}}}}]}}}}]}}\n\n", .{ i, i, if (i == start and overlap) "{" else "{}" });
    }
    if (overlap) try wire.print(std.testing.allocator, "data: {{\"id\":\"c\",\"model\":\"m\",\"choices\":[{{\"index\":0,\"delta\":{{\"tool_calls\":[{{\"index\":{d},\"function\":{{\"arguments\":\"}}\"}}}}]}}}}]}}\n\n", .{start});
}

test "openai-chat-completions/1 counts overlapping calls across groups and excludes sequential prefixes and suffixes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(std.testing.allocator);
    for ([_]usize{ 0, 2, 63, 64, 65 }) |count| {
        for ([_]usize{ 0, 32 }) |split| {
            if (split > count) continue;
            wire.clearRetainingCapacity();
            try chatTestGroup(&wire, 0, 128, false);
            if (split != 0) {
                try chatTestGroup(&wire, 128, split, true);
                try wire.appendSlice(std.testing.allocator, ChatCalls.text);
            }
            if (count != 0) try chatTestGroup(&wire, 128 + split, count - split, true);
            try chatTestGroup(&wire, 128 + count, 128, false);
            try wire.appendSlice(std.testing.allocator, ChatCalls.end);
            const result = validateTestingWire(&tmp, chat_codec, wire.items, 1024 * 1024, .assistant_response);
            if (count == 65) try std.testing.expectError(error.InvalidProviderIndex, result) else try std.testing.expectEqual(count + 256, (try result).output.call_count);
        }
    }
}

test "a complete call that ends with an ordinary stop reason is still a call" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const rows = [_]struct { codec: protocol.Codec, stream: []const u8 }{
        .{ .codec = chat_codec, .stream = comptime chatChunk("{\"tool_calls\":[{\"index\":0,\"id\":\"a\",\"type\":\"function\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}]}", "null") ++
            chatChunk("{}", "\"stop\"") ++ "data: [DONE]\n\n" },
        .{ .codec = messages_codec, .stream = comptime messagesData(messages_start) ++
            messagesData("{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"lookup\",\"input\":{}}}") ++
            messagesData(messages_text_stop) ++
            messagesData("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":7}}") ++
            messagesData(messages_stop) },
    };
    for (rows) |row| {
        const accepted = try validateTestingWire(&tmp, row.codec, row.stream, 64 * 1024, .assistant_response);
        try std.testing.expectEqual(@as(u64, 1), accepted.output.call_count);
    }
}

test "openai-chat-completions/1 names each ended or failed stream by its outcome" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = comptime chatChunk("{\"content\":\"Hi\"}", "null");
    const cases = [_]struct { name: []const u8, stream: []const u8, outcome: anyerror }{
        .{ .name = "no [DONE]", .stream = comptime text ++ chatChunk("{}", "\"stop\""), .outcome = error.IncompleteProviderOutput },
        .{ .name = "ends inside an item", .stream = text, .outcome = error.ProviderConnectionClosed },
        .{ .name = "length", .stream = comptime text ++ chatChunk("{}", "\"length\"") ++ "data: [DONE]\n\n", .outcome = error.ProviderOutputLimit },
        .{ .name = "content_filter", .stream = comptime text ++ chatChunk("{}", "\"content_filter\"") ++ "data: [DONE]\n\n", .outcome = error.PermanentProviderFailure },
        .{ .name = "error inside an item", .stream = comptime text ++ "data: {\"error\":{\"message\":\"busy\",\"type\":\"server_error\",\"code\":null}}\n\n", .outcome = error.TemporaryProviderFailure },
        .{ .name = "overflow", .stream = "data: {\"error\":{\"message\":\"Too long.\",\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\"}}\n\n", .outcome = error.ContextOverflow },
        .{ .name = "lower index", .stream = comptime chatChunk("{\"tool_calls\":[{\"index\":1,\"id\":\"b\",\"function\":{\"name\":\"g\"}},{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"f\"}}]}", "null"), .outcome = error.InvalidProviderIndex },
        .{ .name = "multi-line chunk", .stream = "data: {\"id\":\"c\",\"model\":\"m\",\"choices\":[{\"index\":0,\n" ++ "data: \"delta\":{\"content\":\"a\"},\"finish_reason\":\"stop\"}]}\n\n", .outcome = error.UnsupportedNormalizedLayout },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        try std.testing.expectError(case.outcome, validateTestingWire(&tmp, chat_codec, case.stream, 64 * 1024, .assistant_response));
    }
}

test "a stream that ends or fails inside an open event names its outcome on each codec" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const done = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}}\n\n";
    const completed = "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"response\",\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}]}}\n\n";
    const added = "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[]}}\n\n";
    const error_event = "data: {\"type\":\"error\",\"code\":null,\"message\":\"Something failed.\"}\n\n";
    const cases = [_]struct { name: []const u8, codec: protocol.Codec, stream: []const u8, outcome: ?anyerror }{
        .{ .name = "responses ends cleanly", .codec = pinned, .stream = done ++ completed, .outcome = null },
        .{ .name = "responses ends with a raw partial line", .codec = pinned, .stream = done ++ completed[0 .. completed.len - 3], .outcome = error.IncompleteSseEvent },
        .{ .name = "responses ends inside an open item", .codec = pinned, .stream = added, .outcome = error.ProviderConnectionClosed },
        .{ .name = "responses errors inside an open item", .codec = pinned, .stream = added ++ error_event, .outcome = error.TemporaryProviderFailure },
        .{ .name = "messages ends cleanly", .codec = messages_codec, .stream = messages_recorded, .outcome = null },
        .{ .name = "messages ends with a raw partial line", .codec = messages_codec, .stream = messages_recorded[0 .. messages_recorded.len - 5], .outcome = error.IncompleteSseEvent },
        .{ .name = "messages ends inside an open block", .codec = messages_codec, .stream = messages_cut_in_block, .outcome = error.ProviderConnectionClosed },
        .{ .name = "messages errors inside an open block", .codec = messages_codec, .stream = comptime messages_cut_in_block ++ messagesData("{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}"), .outcome = error.TemporaryProviderFailure },
    };
    for (cases) |case| {
        if (case.outcome) |expected| {
            try std.testing.expectError(expected, validateTestingWire(&tmp, case.codec, case.stream, 64 * 1024, .assistant_response));
        } else {
            _ = validateTestingWire(&tmp, case.codec, case.stream, 64 * 1024, .assistant_response) catch |err| {
                std.debug.print("{s}: unexpected {t}\n", .{ case.name, err });
                return err;
            };
        }
    }
}

fn testingReasoningSse(reasoning: []const u8) ![]u8 {
    const answer = "{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]}";
    return std.testing.allocator.print(
        "data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}\n\n" ++
            "data: {{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{s}}}\n\n" ++
            "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"response\",\"status\":\"completed\",\"output\":[]}}}}\n\n",
        .{ reasoning, answer },
    );
}

test "provider proposal identity uses decoded content domain" {
    const sse = "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"p-é\\n\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"p-\\u00e9\\n\",\"name\":\"bash\",\"call_id\":\"c1\",\"arguments\":\"{}\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"response\",\"status\":\"completed\",\"output\":[]}}\n\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingSse(&tmp, sse, 4096);
    try std.testing.expectEqual(@as(u64, 1), accepted.output.call_count);
    try std.testing.expectEqualSlices(u8, &protocol.contentDigest("p-é\n"), &accepted.first_item.id_digest);
}

test "provider reasoning displays summaries independently of continuation state" {
    const cases = [_][]const u8{ "", ",\"encrypted_content\":null", ",\"encrypted_content\":\"\"", ",\"encrypted_content\":\"opaque\"" };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |state| {
        const reasoning = try std.mem.concat(std.testing.allocator, u8, &.{ "{\"type\":\"reasoning\",\"id\":\"r\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"plan\"}]", state, "}" });
        defer std.testing.allocator.free(reasoning);
        const sse = try testingReasoningSse(reasoning);
        defer std.testing.allocator.free(sse);
        const result = try validateTestingSse(&tmp, sse, 64 * 1024);
        try std.testing.expectEqual(output_format.PartKind.summary_text, result.first_part.?.part_kind);
        try std.testing.expectEqualSlices(u8, &protocol.contentDigest("plan"), &result.first_part.?.content_digest);
    }
}

test "configuration updates after compaction retain their identity and settings" {
    const anchor = "{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"summary\"}";
    const cases = [_]struct { []const u8, ?anyerror }{
        .{ "{\"type\":\"configuration_update\",\"id\":\"cfg\",\"reasoning\":{\"effort\":\"high\"}}", null },
        .{ "{\"type\":\"configuration_update\",\"id\":null,\"text\":{\"format\":{\"type\":\"json_object\"}}}", null },
        .{ "{\"type\":\"configuration_update\",\"reasoning\":{\"effort\":\"medium\"}}", null },
        .{ "{\"type\":\"configuration_update\",\"reasoning\":{\"opaque\":1,\"opaque\":2,\"effort\":\"high\"}}", null },
        .{ "{\"type\":\"configuration_update\",\"reasoning\":{\"effort\":\"low\",\"effort\":\"high\"}}", error.DuplicateJsonField },
        .{ "{\"type\":\"configuration_update\",\"reasoning\":{\"effort\":\"low\",\"eff\\u006frt\":\"high\"}}", error.DuplicateJsonField },
        .{ "{\"reasoning\":{},\"reason\\u0069ng\":{},\"type\":\"configuration_update\"}", error.DuplicateJsonField },
        .{ "{\"type\":\"configuration_update\",\"reasoning\":{\"experimental\":{},\"experimental\":{}}}", error.DuplicateJsonField },
        .{ "{\"type\":\"configuration_update\",\"reasoning\":{\"experimental\":{\"persistent\":{},\"pers\\u0069stent\":{}}}}", error.DuplicateJsonField },
        .{ "{\"type\":\"configuration_update\",\"id\":5}", error.ExpectedJsonString },
        .{ "{\"type\":\"unknown_update\",\"id\":\"cfg\"}", error.UnsupportedItemType },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |row| {
        const sse = try std.mem.concat(std.testing.allocator, u8, &.{
            "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ anchor ++ "}\n\n",
            "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":",
            row[0],
            "}\n\n",
            "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":",
            row[0],
            "}\n\n",
            "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[" ++ anchor ++ ",",
            row[0],
            "]}}\n\n",
        });
        defer std.testing.allocator.free(sse);
        const result = validateTestingOperation(&tmp, sse, 64 * 1024, .compaction);
        if (row[1]) |err| {
            try std.testing.expectError(err, result);
        } else {
            const accepted = try result;
            try std.testing.expectEqual(@as(u64, 2), accepted.output.item_count);
            try std.testing.expect(std.mem.indexOf(u8, accepted.items(), row[0]) != null);
        }
    }
}

test "provider reasoning strings preserve raw items" {
    const values = .{
        "plain",
        @as([64 * 6]u8, @bitCast(@as([64][6]u8, @splat("\\u0041".*)))) ++ "\\u00e9\\u4e2d\\uD83D\\uDE42",
    };
    inline for (values) |value| {
        const reasoning = try std.testing.allocator.print(
            "{{\"type\":\"reasoning\",\"id\":\"r1\",\"encrypted_content\":\"{s}\",\"summary\":[{{\"type\":\"summary_text\",\"text\":\"{s}\"}}]," ++
                "\"content\":[{{\"type\":\"reasoning_text\",\"text\":\"{s}\"}}],\"created_by\":\"kept\",\"future\":{{\"raw\":null}}}}",
            .{ value, value, value },
        );
        defer std.testing.allocator.free(reasoning);
        const sse = try testingReasoningSse(reasoning);
        defer std.testing.allocator.free(sse);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const source = try testingObject(&tmp, sse);
        defer source.file.close(std.testing.io);
        var root: [protocol.max_store_bytes]u8 = undefined;
        const path = root[0..try tmp.dir.realPath(std.testing.io, &root)];
        var used: std.atomic.Value(u64) = .init(0);
        var retained: ?named_scratch.Owner = null;
        const budget = ScratchBudget{ .used = &used, .limit = sse.len + 64 * 1024 };
        var metadata = try output_format.OutputMetadataWriter.init(std.testing.io, path, "metadata", budget, .{}, &retained);
        defer metadata.deinit();
        var data: EventData = undefined;
        try data.init(std.testing.io, path, "data", budget, false, &retained);
        defer data.deinit();
        const accepted = try validate(source.file, sse.len, &metadata, &data, pinned, .assistant_response);
        try std.testing.expectEqual(@as(u64, 2), accepted.item_count);
        try std.testing.expectEqual(@as(u64, 0), accepted.call_count);
        try std.testing.expectEqual(@as(u64, 2), accepted.answer_length);
        try std.testing.expectEqualSlices(u8, &protocol.contentDigest("ok"), &accepted.answer_digest);
        var reader = try output_format.OutputMetadataReader.init(std.testing.io, metadata.file);
        const item = (try reader.nextItem()).?;
        try std.testing.expectEqual(output_format.OutputItemKind.reasoning, item.kind);
        try std.testing.expectEqual(@as(u64, 0), item.ordinal);
        try std.testing.expectEqual(reasoning.len, item.length);
        const retained_bytes = try std.testing.allocator.alloc(u8, reasoning.len);
        defer std.testing.allocator.free(retained_bytes);
        try std.testing.expectEqual(reasoning.len, try accepted.source.readPositionalAll(std.testing.io, retained_bytes, item.start));
        try std.testing.expectEqualStrings(reasoning, retained_bytes);
        try std.testing.expectEqualSlices(u8, &protocol.contentDigest(reasoning), &item.content_digest);
    }
}

test "provider reasoning validation rejects wrong types duplicates and malformed suffixes" {
    const prefix = &@as([257]u8, @splat('a'));
    const cases = .{
        .{ "\"encrypted_content\":17", error.ExpectedJsonString },
        .{ "\"encrypted_content\":{}", error.ExpectedJsonString },
        .{ "\"encrypted_content\":\"opaque\",\"text\":null", error.UnsupportedReasoningText },
        .{ "\"encrypted_content\":\"opaque\",\"status\":\"in_progress\"", error.UnsupportedItemStatus },
        .{ "\"encrypted_content\":\"opaque\",\"encr\\u0079pted_content\":\"second\"", error.DuplicateJsonField },
        .{ "\"encrypted_content\":\"opaque\",\"summary\":[{\"type\":\"summary_text\",\"text\":null}]", error.ExpectedJsonString },
        .{ "\"encrypted_content\":\"opaque\",\"content\":[{\"type\":\"reasoning_text\",\"text\":{}}]", error.ExpectedJsonString },
        .{ "\"encrypted_content\":\"opaque\",\"summary\":[{\"type\":\"reasoning_text\",\"text\":\"x\"}]", error.UnsupportedReasoningBlock },
        .{ "\"encrypted_content\":\"opaque\",\"content\":[{\"type\":\"summary_text\",\"text\":\"x\"}]", error.UnsupportedReasoningBlock },
        .{ "\"encrypted_content\":\"opaque\",\"summary\":[{\"type\":\"summary_text\"}]", error.MissingProviderField },
        .{ "\"encrypted_content\":\"opaque\",\"content\":[{\"type\":\"reasoning_text\",\"text\":\"a\",\"te\\u0078t\":\"b\"}]", error.DuplicateJsonField },
        .{ "\"encrypted_content\":\"" ++ prefix ++ "\\q\"", error.InvalidJsonEscape },
        .{ "\"encrypted_content\":\"" ++ prefix ++ "\xff\"", error.InvalidJsonUtf8 },
        .{ "\"encrypted_content\":\"" ++ prefix ++ "\xe2\"", error.InvalidJsonUtf8 },
        .{ "\"encrypted_content\":\"" ++ prefix ++ "\\uD800x\"", error.InvalidJsonSurrogate },
        .{ "\"encrypted_content\":\"" ++ prefix ++ "\\uDC00\"", error.InvalidJsonSurrogate },
        .{ "\"encrypted_content\":\"opaque\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"" ++ prefix ++ "\\uD800\\u0041\"}]", error.InvalidJsonSurrogate },
        .{ "\"encrypted_content\":\"opaque\",\"content\":[{\"type\":\"reasoning_text\",\"text\":\"" ++ prefix ++ "\\q\"}]", error.InvalidJsonEscape },
        .{ "\"encrypted_content\":\"opaque\",\"future\":[1,]", error.InvalidJsonValue },
    };
    inline for (cases) |case| {
        const reasoning = try std.testing.allocator.print("{{\"type\":\"reasoning\",\"id\":\"r1\",{s}}}", .{case[0]});
        defer std.testing.allocator.free(reasoning);
        const sse = try testingReasoningSse(reasoning);
        defer std.testing.allocator.free(sse);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try std.testing.expectError(case[1], validateTestingSse(&tmp, sse, 64 * 1024));
    }

    const valid = "{\"type\":\"reasoning\",\"id\":\"r1\",\"encr\\u0079pted_content\":\"\\u0000\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"\"}],\"content\":[{\"type\":\"reasoning_text\",\"text\":\"\"}]}";
    const sse = try testingReasoningSse(valid);
    defer std.testing.allocator.free(sse);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectEqual(@as(u64, 2), (try validateTestingSse(&tmp, sse, 64 * 1024)).output.item_count);
}

test "provider added identity permits incomplete content and must match the completed item" {
    const done = "{\"type\":\"reasoning\",\"id\":\"r1\",\"status\":\"completed\",\"encrypted_content\":\"opaque\",\"future\":\"one\"}";
    const added_items = .{
        .{ "{\"type\":\"reasoning\",\"id\":\"r1\",\"status\":\"in_progress\",\"encrypted_content\":\"\"}", false },
        .{ "{\"type\":\"reasoning\",\"id\":\"other\"}", true },
        .{ "{\"type\":\"message\",\"id\":\"r1\"}", true },
    };
    const tail = try testingReasoningSse(done);
    defer std.testing.allocator.free(tail);
    inline for (added_items) |case| {
        const sse = try std.testing.allocator.print(
            "data: {{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{s}}}\n\n{s}",
            .{ case[0], tail },
        );
        defer std.testing.allocator.free(sse);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        if (case[1]) {
            try std.testing.expectError(error.ContradictoryProviderOutput, validateTestingSse(&tmp, sse, 64 * 1024));
        } else {
            const accepted = try validateTestingSse(&tmp, sse, 64 * 1024);
            try std.testing.expectEqual(@as(u64, 2), accepted.output.item_count);
            try std.testing.expectEqualSlices(u8, &protocol.contentDigest(done), &accepted.first_item.content_digest);
        }
    }
}

test "provider preserves ordered trustworthy function call envelopes" {
    const first = "{\"type\":\"function_call\",\"id\":\"item-1\",\"status\":\"completed\",\"name\":\"bash\",\"call_id\":\"call\\nA\",\"arguments\":\"{\\\"cmd\\\":\\\"one\\\"}\"}";
    const second = "{\"type\":\"function_call\",\"id\":\"item-2\",\"status\":\"completed\",\"name\":\"bash\",\"call_id\":\"call-B\",\"arguments\":\"{\\\"cmd\\\":\\\"two\\\"}\"}";
    const valid = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ first ++ "}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":" ++ second ++ "}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"response-1\",\"status\":\"completed\",\"output\":[]}}\n\n";
    var valid_tmp = std.testing.tmpDir(.{});
    defer valid_tmp.cleanup();
    const accepted = try validateTestingSse(&valid_tmp, valid, 64 * 1024);
    try std.testing.expectEqual(@as(u64, 2), accepted.output.item_count);
    try std.testing.expectEqual(@as(u64, 2), accepted.output.call_count);
    try std.testing.expectEqual(@as(u64, 0), accepted.output.answer_length);
    try std.testing.expectEqual(@as(u64, 2 * 7 * 104), accepted.metadata_bytes);

    const invalid_second = "{\"type\":\"function_call\",\"id\":\"item-2\",\"status\":\"completed\",\"name\":\"edit\",\"call_id\":\"call-B\",\"arguments\":\"{}\"}";
    const late_invalid = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ first ++ "}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":" ++ invalid_second ++ "}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"response-2\",\"status\":\"completed\",\"output\":[]}}\n\n";
    var invalid_tmp = std.testing.tmpDir(.{});
    defer invalid_tmp.cleanup();
    const mixed = try validateTestingSse(&invalid_tmp, late_invalid, 64 * 1024);
    try std.testing.expectEqual(@as(u64, 2), mixed.output.call_count);

    const message = "{\"type\":\"message\",\"id\":\"message-1\",\"status\":\"completed\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"late\",\"annotations\":[]}]}";
    const late_message = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ first ++ "}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":" ++ message ++ "}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"late\",\"status\":\"completed\",\"output\":[]}}\n\n";
    var order_tmp = std.testing.tmpDir(.{});
    defer order_tmp.cleanup();
    const late = try validateTestingSse(&order_tmp, late_message, 64 * 1024);
    try std.testing.expectEqual(protocol.contentDigest("late"), late.output.answer_digest);
}

test "function call argument stream events are scratch and completed items remain authority" {
    const complete = "{\"type\":\"function_call\",\"id\":\"item-1\",\"status\":\"completed\",\"name\":\"bash\",\"call_id\":\"call-1\",\"arguments\":\"{\\\"cmd\\\":\\\"echo ok\\\"}\"}";
    const stream = "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"item-1\"}}\n\n" ++
        "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"item_id\":\"item-1\",\"delta\":\"ignored\"}\n\n" ++
        "data: {\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"item_id\":\"item-1\",\"arguments\":\"ignored\"}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ complete ++ "}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"response-1\",\"status\":\"completed\",\"output\":[" ++ complete ++ "]}}\n\n";
    var valid_tmp = std.testing.tmpDir(.{});
    defer valid_tmp.cleanup();
    const accepted = try validateTestingSse(&valid_tmp, stream, 64 * 1024);
    try std.testing.expectEqual(@as(u64, 1), accepted.output.call_count);
    try std.testing.expectEqual(@as(u64, 7 * 104), accepted.metadata_bytes);

    const malformed = "{\"type\":\"function_call\",\"id\":\"item-1\",\"name\":\"bash\",\"call_id\":\"call-1\"}";
    const malformed_stream = "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{}\"}\n\n" ++
        "data: {\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"{}\"}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ malformed ++ "}\n\n";
    var malformed_tmp = std.testing.tmpDir(.{});
    defer malformed_tmp.cleanup();
    try std.testing.expectError(error.MissingProviderField, validateTestingSse(&malformed_tmp, malformed_stream, 64 * 1024));
}

test "provider rejects unsupported consequential function call controls" {
    const supported = "{\"type\":\"function_call\",\"id\":\"item-1\",\"status\":\"completed\",\"name\":\"bash\",\"call_id\":\"call-1\",\"arguments\":\"{}\",\"caller\":{\"type\":\"direct\",\"future\":1},\"async\":false,\"namespace\":\"\",\"encrypted_function_args\":null}";
    const cases = .{
        .{ supported, false },
        .{ "{\"type\":\"function_call\",\"id\":\"item-1\",\"name\":\"bash\",\"call_id\":\"call-1\",\"arguments\":\"{}\",\"caller\":{\"type\":\"program\"}}", true },
        .{ "{\"type\":\"function_call\",\"id\":\"item-1\",\"name\":\"bash\",\"call_id\":\"call-1\",\"arguments\":\"{}\",\"caller\":{}}", true },
        .{ "{\"type\":\"function_call\",\"id\":\"item-1\",\"name\":\"bash\",\"call_id\":\"call-1\",\"arguments\":\"{}\",\"async\":true}", true },
        .{ "{\"type\":\"function_call\",\"id\":\"item-1\",\"name\":\"bash\",\"call_id\":\"call-1\",\"arguments\":\"{}\",\"namespace\":\"remote\"}", true },
        .{ "{\"type\":\"function_call\",\"id\":\"item-1\",\"name\":\"bash\",\"call_id\":\"call-1\",\"arguments\":\"{}\",\"encrypted_function_args\":\"opaque\"}", true },
    };
    inline for (cases) |case| {
        const sse = try std.testing.allocator.print(
            "data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}\n\n" ++
                "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"response-1\",\"status\":\"completed\",\"output\":[{s}]}}}}\n\n",
            .{ case[0], case[0] },
        );
        defer std.testing.allocator.free(sse);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        if (case[1]) {
            if (validateTestingSse(&tmp, sse, 64 * 1024)) |_| {
                return error.ExpectedRejection;
            } else |err| {
                try std.testing.expectEqualStrings("unsupported_provider_output", failureCode(err));
            }
        } else {
            const accepted = try validateTestingSse(&tmp, sse, 64 * 1024);
            try std.testing.expectEqual(@as(u64, 1), accepted.output.call_count);
        }
    }
}

test "metadata notification is not output or completion authority" {
    const notification = "data: {\"type\":\"response.metadata\",\"sequence_number\":5,\"response_id\":\"synthetic\",\"metadata\":{\"openai_chatgpt_moderation_metadata\":{\"prompt\":{},\"generation\":{},\"tool_call\":{},\"tool_response\":{}}}}\n\n";
    const item = "{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"status\":\"completed\",\"content\":[{\"type\":\"output_text\",\"text\":\"OK\",\"annotations\":[]}],\"phase\":\"final_answer\"}";
    const done = "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ item ++ "}\n\n";
    const terminal = "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"response\",\"status\":\"completed\",\"output\":[" ++ item ++ "]}}\n\n";
    for ([_][]const u8{ notification ++ done ++ terminal, done ++ notification ++ terminal }) |sse| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const accepted = try validateTestingSse(&tmp, sse, 4096);
        try std.testing.expectEqual(@as(u64, 1), accepted.output.item_count);
        try std.testing.expectEqual(@as(u64, 0), accepted.output.call_count);
        try std.testing.expectEqual(@as(u64, 2), accepted.output.answer_length);
        try std.testing.expectEqualSlices(u8, &protocol.contentDigest("OK"), &accepted.output.answer_digest);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.ProviderConnectionClosed, validateTestingSse(&tmp, notification, 4096));
    try std.testing.expectError(error.MissingProviderOutputItems, validateTestingSse(&tmp, notification ++ terminal, 4096));
    try std.testing.expectError(error.LateProviderOutput, validateTestingSse(&tmp, done ++ terminal ++ notification, 4096));
    for ([_][]const u8{
        "{\"type\":\"response.metadata.future\",\"item\":null,\"output_index\":\"unused\"}",
        "{\"type\":\"codex.response.metadata\",\"response\":{\"status\":\"failed\"}}",
        "{\"type\":\"future.notice\",\"future\":[null,true,{}]}",
        "{\"type\":\"response.output_item_future\"}",
    }) |event| {
        const unknown = try std.testing.allocator.print("data: {s}\n\n", .{event});
        defer std.testing.allocator.free(unknown);
        const sse = try std.testing.allocator.print("{s}{s}{s}", .{ done, unknown, terminal });
        defer std.testing.allocator.free(sse);
        const accepted = try validateTestingSse(&tmp, sse, 4096);
        try std.testing.expectEqual(@as(u64, 1), accepted.output.item_count);
        try std.testing.expectEqual(@as(u64, 0), accepted.output.call_count);
        try std.testing.expectEqual(protocol.contentDigest("OK"), accepted.output.answer_digest);
        try std.testing.expectError(error.ProviderConnectionClosed, validateTestingSse(&tmp, unknown, 4096));
    }
    try std.testing.expectError(error.UnsupportedEventType, validateTestingSse(&tmp, "data: {\"type\":\"response.output_item.future\"}\n\n" ++ done ++ terminal, 4096));
    try std.testing.expectError(error.MissingProviderField, validateTestingSse(&tmp, "data: {\"type\":\"response.output_item.done\",\"output_index\":0}\n\n" ++ terminal, 4096));
    try std.testing.expectError(error.DuplicateJsonField, validateTestingSse(&tmp, "data: {\"type\":\"future.notice\",\"type\":\"response.completed\"}\n\n" ++ done ++ terminal, 4096));
    try std.testing.expectError(error.InvalidJsonValue, validateTestingSse(&tmp, "data: {\"type\":\"future.notice\",\"future\":!}\n\n" ++ done ++ terminal, 4096));
}

test "escaped envelope keys name their fields and repeated unknown keys stay unread" {
    const item = "{\"type\":\"message\",\"id\":\"m\",\"r\\u006fle\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"te\\u0078t\":\"ok\"}]}";
    const done = "data: {\"ty\\u0070e\":\"response.output_item.done\",\"output_\\u0069ndex\":0,\"it\\u0065m\":" ++ item ++ ",\"x\":1,\"x\":2}\n\n";
    const completed = "data: {\"type\":\"response.completed\",\"resp\\u006fnse\":{\"id\":\"r\",\"st\\u0061tus\":\"completed\",\"output\":[],\"x\":1,\"x\":2},\"x\":1,\"x\":2}\n\n";
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const accepted = try validateTestingSse(&tmp, done ++ completed, 4096);
    try std.testing.expectEqual(@as(u64, 1), accepted.output.item_count);
    try std.testing.expectEqual(protocol.contentDigest("ok"), accepted.output.answer_digest);
    try std.testing.expectEqual(protocol.contentDigest(item), accepted.first_item.content_digest);
    try std.testing.expectEqual(@as(u64, 6 * 104), accepted.metadata_bytes);
    try std.testing.expectError(error.DuplicateJsonField, validateTestingSse(&tmp, done ++ "data: {\"type\":\"response.completed\",\"ty\\u0070e\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\",\"output\":[]}}\n\n", 4096));
}

test "Bash proposal metadata growth is linear and disk-backed" {
    const action_count = 1_000;
    var bytes: [1024 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    var item_buffer: [256]u8 = undefined;
    for (0..action_count) |index| {
        const item = try std.fmt.bufPrint(
            &item_buffer,
            "{{\"type\":\"function_call\",\"id\":\"item-{d}\",\"status\":\"completed\",\"name\":\"bash\",\"call_id\":\"call-{d}\",\"arguments\":\"{{}}\"}}",
            .{ index, index },
        );
        var event_buffer: [512]u8 = undefined;
        try writer.writeAll(try std.fmt.bufPrint(
            &event_buffer,
            "data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{s}}}\n\n",
            .{ index, item },
        ));
    }
    try writer.writeAll("data: {\"type\":\"response.completed\",\"response\":{\"id\":\"growth\",\"status\":\"completed\",\"output\":[");
    for (0..action_count) |index| {
        if (index != 0) try writer.writeAll(",");
        try writer.writeAll(try std.fmt.bufPrint(
            &item_buffer,
            "{{\"type\":\"function_call\",\"id\":\"item-{d}\",\"status\":\"completed\",\"name\":\"bash\",\"call_id\":\"call-{d}\",\"arguments\":\"{{}}\"}}",
            .{ index, index },
        ));
    }
    try writer.writeAll("]}}\n\n");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const validated = try validateTestingSse(
        &tmp,
        writer.buffered(),
        action_count * 7 * 104,
    );
    try std.testing.expectEqual(@as(u64, action_count), validated.output.call_count);
    try std.testing.expectEqual(@as(u64, action_count * 7 * 104), validated.metadata_bytes);
    try std.testing.expect(@sizeOf(Validated) < protocol.content_window_bytes);
}

test "provider field collection cannot grant authority through escaped metadata keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const item = "{\"type\":\"compaction\",\"id\":\"c\",\"encrypted_content\":\"opaque\",\"internal_chat_message_metadata_passthrough\":{\"cell_\\u0069d\":null,\"unknown\":{\"nested\":[1,true]}}}";
    try std.testing.expectError(error.UnsupportedMetadataAuthority, importTestingItem(&tmp, item, .compaction));
}

test "provider authority metadata rejects every supported item" {
    const prefixes = .{
        "{\"type\":\"function_call\",\"id\":\"c\",\"name\":\"bash\",\"call_id\":\"call\",\"arguments\":\"{}\"",
        "{\"type\":\"message\",\"id\":\"m\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"ok\"}]",
        "{\"type\":\"reasoning\",\"id\":\"r\",\"encrypted_content\":\"opaque\"",
        "{\"type\":\"compaction\",\"id\":\"b\",\"encrypted_content\":\"opaque\"",
    };
    inline for (prefixes, 0..) |prefix, index| {
        inline for (.{ "cell_id", "cell_\\u0069d", "executed_tool_calls", "executed_tool_\\u0063alls", "tool_calls_complete", "tool_calls_\\u0063omplete", "future" }) |key| {
            const item = try std.testing.allocator.print("{s},\"internal_chat_message_metadata_passthrough\":{{\"{s}\":null}}}}", .{ prefix, key });
            defer std.testing.allocator.free(item);
            const sse = if (index == 2) try testingReasoningSse(item) else try std.testing.allocator.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}\n\n" ++
                "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"response\",\"status\":\"completed\",\"output\":[{s}]}}}}\n\n", .{ item, item });
            defer std.testing.allocator.free(sse);
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const purpose: output_format.ModelOperationKind = if (index == 3) .compaction else .assistant_response;
            if (comptime std.mem.eql(u8, key, "future")) {
                _ = try validateTestingOperation(&tmp, sse, 4096, purpose);
            } else {
                try std.testing.expectError(error.UnsupportedMetadataAuthority, validateTestingOperation(&tmp, sse, 4096, purpose));
            }
        }
    }
}

test "fuzz provider decoded answers and rejection" {
    try std.testing.fuzz({}, fuzzAnswer, .{ .corpus = &.{
        "\x00\x00\x00\x00",
        "\x10\x41\x00\x00\x00\xe9\x00\x00\x00\x00\xd8\x00\x00",
    } });
}

fn fuzzAnswer(_: void, smith: *std.testing.Smith) !void {
    var text_buffer: [128]u8 = undefined;
    var text = std.Io.Writer.fixed(&text_buffer);
    try text.writeAll("\x00\"\n\\€𐀀");
    const count = smith.valueRangeAtMost(u8, 0, 16);
    for (0..count) |_| {
        var scalar = smith.valueRangeAtMost(u21, 0, 0x10f7ff);
        if (scalar >= 0xd800) scalar += 0x800;
        var encoded: [4]u8 = undefined;
        const length = try std.unicode.utf8Encode(scalar, &encoded);
        try text.writeAll(encoded[0..length]);
    }
    const expected_digest = protocol.contentDigest(text.buffered());
    inline for (.{ false, true }) |escape_unicode| {
        var item_buffer: [512]u8 = undefined;
        var item = std.Io.Writer.fixed(&item_buffer);
        try item.writeAll("{\"type\":\"message\",\"id\":\"answer\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":");
        try std.json.Stringify.value(text.buffered(), .{ .escape_unicode = escape_unicode }, &item);
        try item.writeAll("}]}");

        var stream_buffer: [3 * 512]u8 = undefined;
        var stream = std.Io.Writer.fixed(&stream_buffer);
        try stream.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s}}}\n\n" ++
            "data: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"response\",\"status\":\"completed\",\"output\":[{s}]}}}}\n\n", .{ item.buffered(), item.buffered() });
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const accepted = try validateTestingSse(&tmp, stream.buffered(), 4096);
        try std.testing.expectEqual(@as(u64, 1), accepted.output.item_count);
        try std.testing.expectEqual(@as(u64, 0), accepted.output.call_count);
        try std.testing.expectEqual(@as(u64, text.buffered().len), accepted.output.answer_length);
        try std.testing.expectEqualSlices(u8, &expected_digest, &accepted.output.answer_digest);
        try std.testing.expectError(error.IncompleteSseEvent, validateTestingSse(&tmp, stream.buffered()[0 .. stream.buffered().len - 2], 4096));
        stream = .fixed(&stream_buffer);
        try stream.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{s},\"late\":\"\xff\"}}\n\n", .{item.buffered()});
        try std.testing.expectError(error.InvalidJsonUtf8, validateTestingSse(&tmp, stream.buffered(), 4096));
    }
}
