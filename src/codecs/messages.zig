const std = @import("std");
const codec_abi = @import("../codec_abi.zig");
const json = @import("json.zig");
const import_transcript = @import("../import_transcript.zig");

const Range = codec_abi.Range;
const Reason = codec_abi.Reason;

pub const dialect: codec_abi.Dialect = .anthropic_messages;

pub const manifest: codec_abi.Manifest = .{
    .observe = .{
        .request_id = "request-id",
    },
};

pub const RequestHeader = enum(u8) { accept, @"anthropic-version", @"anthropic-beta" };

pub const anthropic_version = "2023-06-01";
const thinking_binding_beta = "thinking-binding-controls-2026-08-01";

const thinking_disabled = ",\"thinking\":{\"type\":\"disabled\"}";
const adaptive_dropping_blocks_whose_prefix_changed = ",\"thinking\":{\"type\":\"adaptive\",\"display\":\"summarized\",\"block_binding\":{\"prefix_mismatch_behavior\":\"drop_block\"}}";

fn thinkingMember(effort: ?codec_abi.Effort, replayed: bool) ?[]const u8 {
    if (effort) |value| return if (value == .none) thinking_disabled else adaptive_dropping_blocks_whose_prefix_changed;
    return if (replayed) adaptive_dropping_blocks_whose_prefix_changed else null;
}

pub fn requestHeaders(settings: *const codec_abi.Settings, out: *codec_abi.Headers) void {
    _ = settings;
    out.clear();
    out.add(RequestHeader.accept, "text/event-stream");
    out.add(RequestHeader.@"anthropic-version", anthropic_version);
    out.add(RequestHeader.@"anthropic-beta", thinking_binding_beta);
}

const max_id_bytes = 128;
const max_category_bytes = 128;
const max_explanation_bytes = 512;
const max_completed_bytes = 1536;

fn Buffer(comptime capacity_bytes: usize) type {
    return struct {
        const capacity = capacity_bytes;
        bytes: [capacity_bytes]u8 = undefined,
        len: u16 = 0,

        fn set(self: *@This(), source: []const u8) void {
            @memcpy(self.bytes[0..source.len], source);
            self.len = @intCast(source.len);
        }

        fn slice(self: *const @This()) []const u8 {
            return self.bytes[0..self.len];
        }
    };
}

pub const Stop = enum(u8) { none, end_turn, tool_use, refusal, max_tokens, model_context_window_exceeded, pause_turn, schema_enforcement_failed, other };

pub const Stream = struct {
    operation: codec_abi.Operation,
    phase: Phase = .before_start,
    document: u64 = 0,
    next_index: u64 = 0,
    block: BlockType = undefined,
    block_index: u64 = 0,
    signature: bool = false,
    arguments: u64 = 0,
    id: Buffer(max_id_bytes) = .{},
    model: Buffer(codec_abi.max_model_bytes) = .{},
    input: ?u64 = null,
    cache_write: ?u64 = null,
    cache_read: ?u64 = null,
    output: ?u64 = null,
    stop: Stop = .none,
    details: struct {
        category: ?Buffer(max_category_bytes) = null,
        explanation: ?Buffer(max_explanation_bytes) = null,
    } = .{},
};

pub fn begin(operation: codec_abi.Operation) Stream {
    return .{ .operation = operation };
}

pub fn finish(stream: *const Stream) ?Reason {
    return switch (stream.phase) {
        .stopped => null,
        .in_block => .provider_connection_closed,
        else => .incomplete_provider_output,
    };
}

pub const compacts = false;
pub const summarizes = true;
pub const text_before_calls = false;
pub const tool_result_images = true;

const no_calls_in_words = ",{\"type\":\"text\",\"text\":\"" ++ codec_abi.summary_without_calls ++ "\"}";

pub fn declaresTools() bool {
    return false;
}

pub fn effortChangeRefused(scratch: *const ClassifyScratch, status: u16, body: []const u8) bool {
    _ = scratch;
    _ = status;
    _ = body;
    return false;
}

const Messages = enum(u8) {
    unopened,
    first,
    comma,

    const Event = enum { history_start, message };

    fn next(messages: Messages, event: Event) Messages {
        return switch (event) {
            .history_start => if (messages == .unopened) .first else messages,
            .message => .comma,
        };
    }
};

pub const Carry = struct {
    messages: Messages = .unopened,
    open: Open = .none,
    block: enum(u8) { first, comma } = .first,
    tools_open: bool = false,
    part_comma: bool = false,
    thinking: bool = false,
};

const Open = enum(u8) { none, user, assistant };

pub fn initial(starting_effort: ?codec_abi.Effort) Carry {
    _ = starting_effort;
    return .{};
}

pub const Encoder = struct {
    carry: Carry,
    effort: ?codec_abi.Effort = null,
    effort_seen: bool = false,
    item: enum(u8) { none, reasoning, message, call } = .none,
    member: bool = false,
    digits: [10]u8 = undefined,

    pub fn encodeItem(self: *Encoder, header: *const codec_abi.ItemHeader, out: *codec_abi.Pieces) error{Declined}!void {
        out.len = 0;
        switch (header.item) {
            .settings => |*settings| {
                if (settings.output_limit == 0) return error.Declined;
                out.literal("{\"model\":\"");
                out.content(0, .json_string_v1);
                const digits = std.fmt.bufPrint(&self.digits, "{d}", .{settings.output_limit}) catch unreachable;
                out.literal("\",\"max_tokens\":");
                out.literal(digits);
                out.literal(",\"stream\":true,\"cache_control\":{\"type\":\"ephemeral\"}");
            },
            .message => |author| {
                if (author == .instruction and self.carry.messages == .unopened) {
                    out.literal(",\"system\":\"");
                    out.content(0, .json_string_v1);
                    out.literal("\"");
                    return;
                }
                self.ensure(.user, out);
                out.literal("{\"type\":\"text\",\"text\":\"");
                if (header.has(1)) {
                    out.content(1, .json_string_v1);
                    out.literal("\"},{\"type\":\"text\",\"text\":\"");
                }
                out.content(0, .json_string_v1);
                out.literal("\"}");
            },
            .output_open => |output| {
                self.member = false;
                switch (output.kind) {
                    .reasoning => {
                        self.ensure(.assistant, out);
                        out.literal("{");
                        self.item = .reasoning;
                        self.carry.thinking = true;
                    },
                    .message => self.item = .message,
                    .function_call => {
                        self.ensure(.assistant, out);
                        out.literal("{\"type\":\"tool_use\",\"id\":\"");
                        out.content(1, .json_string_v1);
                        out.literal("\",\"name\":\"");
                        out.content(0, .json_string_v1);
                        out.literal("\",\"input\":");
                        out.object(2);
                        self.item = .call;
                    },
                    .compaction, .web_search_call, .reasoning_deadline, .current_time_reminder, .clock_call, .clock_call_output => return error.Declined,
                }
            },
            .output_part => |part| switch (self.item) {
                .reasoning => {
                    if (part.kind != .reasoning_text or !header.has(0)) return error.Declined;
                    out.literal("\"thinking\":\"");
                    out.content(0, .json_string_v1);
                    out.literal("\"");
                    self.member = true;
                },
                .message => {
                    if (part.kind != .output_text and part.kind != .refusal) return error.Declined;
                    if (!header.has(0)) return error.Declined;
                    if (self.member) {
                        out.literal("},{\"type\":\"text\",\"text\":\"");
                    } else {
                        self.ensure(.assistant, out);
                        out.literal("{\"type\":\"text\",\"text\":\"");
                    }
                    out.content(0, .json_string_v1);
                    out.literal("\"");
                    self.member = true;
                },
                .call, .none => return error.Declined,
            },
            .output_close => {
                switch (self.item) {
                    .reasoning => {
                        if (!self.member and !header.has(0)) return error.Declined;
                        if (header.has(0)) {
                            if (self.member) out.literal(",");
                            out.content(0, .verbatim);
                        }
                        out.literal("}");
                    },
                    .message => if (self.member) {
                        if (header.has(0)) {
                            out.literal(",");
                            out.content(0, .verbatim);
                        }
                        out.literal("}");
                    },
                    .call => {
                        if (header.has(0)) {
                            out.literal(",");
                            out.content(0, .verbatim);
                        }
                        out.literal("}");
                    },
                    .none => return error.Declined,
                }
                self.item = .none;
                self.member = false;
            },
            .tool_result => {
                self.ensure(.user, out);
                out.literal("{\"type\":\"tool_result\",\"tool_use_id\":\"");
                out.content(0, .json_string_v1);
                out.literal("\",\"content\":\"");
                out.content(1, .json_string_v1);
                out.literal("\"}");
            },
            .image_message_open => |author| {
                _ = author;
                self.ensure(.user, out);
                self.carry.part_comma = false;
            },
            .image_message_close => {},
            .image_tool_open => {
                self.ensure(.user, out);
                self.carry.part_comma = false;
                out.literal("{\"type\":\"tool_result\",\"tool_use_id\":\"");
                out.content(0, .json_string_v1);
                out.literal("\",\"content\":[");
            },
            .image_tool_close => {
                out.literal("]}");
            },
            .input_text => {
                self.partSeparator(out);
                out.literal("{\"type\":\"text\",\"text\":\"");
                out.content(0, .json_string_v1);
                out.literal("\"}");
            },
            .input_image => |mime| {
                self.partSeparator(out);
                out.literal(switch (mime) {
                    .png => "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/png\",\"data\":\"",
                    .jpeg => "{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":\"image/jpeg\",\"data\":\"",
                });
                out.base64(0);
                out.literal("\"}}");
            },
            .operation => |effort| {
                self.effort = effort;
                self.effort_seen = true;
            },
            .effort_update => |effort| {
                self.effort = effort;
                self.effort_seen = true;
            },
            .required_read, .declare_open, .declared_tool, .declare_close => return error.Declined,
            .history_start => {
                if (self.carry.messages == .unopened) out.literal(",\"messages\":[");
                self.carry.messages = self.carry.messages.next(.history_start);
            },
            .history_end => {},
            .compaction_trigger => return error.Declined,
            .summary_request => {
                self.ensure(.user, out);
                out.literal("{\"type\":\"text\",\"text\":\"");
                out.content(0, .json_string_v1);
                out.literal("\"}" ++ no_calls_in_words);
            },
            .tools_start => {
                if (self.carry.messages != .comma) return error.Declined;
                out.literal(if (self.carry.open != .none) "]}]" else "]");
                self.carry.open = .none;
                self.carry.tools_open = false;
            },
            .tool => {
                out.literal(if (self.carry.tools_open) "," else ",\"tools\":[");
                self.carry.tools_open = true;
                out.literal("{\"name\":\"");
                out.content(0, .json_string_v1);
                out.literal("\",\"description\":\"");
                out.content(1, .json_string_v1);
                out.literal("\",\"input_schema\":");
                out.content(2, .verbatim);
                out.literal("}");
            },
            .web_search => return error.Declined,
            .text_format => {
                if (!self.effort_seen or self.effort == .persistent) return error.Declined;
                if (self.carry.tools_open) {
                    out.literal("]");
                    self.carry.tools_open = false;
                }
                const schema = header.has(0);
                if (thinkingMember(self.effort, self.carry.thinking)) |member| out.literal(member);
                const effort_config: ?codec_abi.Effort = if (self.effort) |effort| if (effort == .none) null else effort else null;
                if (effort_config) |effort| {
                    if (schema) {
                        out.literal(effortWithSchema(effort));
                        out.content(0, .verbatim);
                        out.literal("}}");
                    } else out.literal(effortOnly(effort));
                } else if (schema) {
                    out.literal(",\"output_config\":{\"format\":{\"type\":\"json_schema\",\"schema\":");
                    out.content(0, .verbatim);
                    out.literal("}}");
                }
            },
            .request_end => out.literal("}"),
        }
    }

    fn ensure(self: *Encoder, role: Open, out: *codec_abi.Pieces) void {
        if (self.carry.open == role) {
            if (self.carry.block == .comma) out.literal(",");
            self.carry.block = .comma;
            return;
        }
        if (self.carry.open != .none) {
            out.literal("]},");
        } else if (self.carry.messages == .comma) {
            out.literal(",");
        }
        out.literal(switch (role) {
            .user => "{\"role\":\"user\",\"content\":[",
            .assistant => "{\"role\":\"assistant\",\"content\":[",
            .none => unreachable,
        });
        self.carry.open = role;
        self.carry.messages = self.carry.messages.next(.message);
        self.carry.block = .comma;
    }

    fn partSeparator(self: *Encoder, out: *codec_abi.Pieces) void {
        if (self.carry.part_comma) out.literal(",");
        self.carry.part_comma = true;
    }
};

fn effortOnly(effort: codec_abi.Effort) []const u8 {
    return switch (effort) {
        inline else => |value| comptime ",\"output_config\":{\"effort\":\"" ++ @tagName(value) ++ "\"}",
    };
}

fn effortWithSchema(effort: codec_abi.Effort) []const u8 {
    return switch (effort) {
        inline else => |value| comptime ",\"output_config\":{\"effort\":\"" ++ @tagName(value) ++ "\",\"format\":{\"type\":\"json_schema\",\"schema\":",
    };
}

const Slot = enum {
    type,
    index,
    content_block,
    block_type,
    block_id,
    block_name,
    block_text,
    block_thinking,
    block_data,
    delta_type,
    delta_text,
    delta_thinking,
    delta_signature,
    delta_partial_json,
    delta_stop_reason,
    delta_stop_details,
    stop_details_category,
    stop_details_explanation,
    message_id,
    message_model,
    message_input,
    message_cache_write,
    message_cache_read,
    usage,
    usage_input,
    usage_cache_write,
    usage_cache_read,
    usage_output,
    error_type,
    error_message,
    error_code,
    id,
    name,
    input_json,
    text,
    thinking,
    signature,
    data,
    model,
    stop_reason,
    refusal,
    refusal_category,
    refusal_explanation,
    reason,
};

fn pathOf(slot: Slot) []const []const u8 {
    return switch (slot) {
        .type => &.{"type"},
        .index => &.{"index"},
        .content_block => &.{"content_block"},
        .block_type => &.{ "content_block", "type" },
        .block_id => &.{ "content_block", "id" },
        .block_name => &.{ "content_block", "name" },
        .block_text => &.{ "content_block", "text" },
        .block_thinking => &.{ "content_block", "thinking" },
        .block_data => &.{ "content_block", "data" },
        .delta_type => &.{ "delta", "type" },
        .delta_text => &.{ "delta", "text" },
        .delta_thinking => &.{ "delta", "thinking" },
        .delta_signature => &.{ "delta", "signature" },
        .delta_partial_json => &.{ "delta", "partial_json" },
        .delta_stop_reason => &.{ "delta", "stop_reason" },
        .delta_stop_details => &.{ "delta", "stop_details" },
        .stop_details_category => &.{ "delta", "stop_details", "category" },
        .stop_details_explanation => &.{ "delta", "stop_details", "explanation" },
        .message_id => &.{ "message", "id" },
        .message_model => &.{ "message", "model" },
        .message_input => &.{ "message", "usage", "input_tokens" },
        .message_cache_write => &.{ "message", "usage", "cache_creation_input_tokens" },
        .message_cache_read => &.{ "message", "usage", "cache_read_input_tokens" },
        .usage => &.{"usage"},
        .usage_input => &.{ "usage", "input_tokens" },
        .usage_cache_write => &.{ "usage", "cache_creation_input_tokens" },
        .usage_cache_read => &.{ "usage", "cache_read_input_tokens" },
        .usage_output => &.{ "usage", "output_tokens" },
        .error_type => &.{ "error", "type" },
        .error_message => &.{ "error", "message" },
        .error_code => &.{ "error", "details", "error_code" },
        .id => &.{"id"},
        .name => &.{"name"},
        .input_json => &.{"input_json"},
        .text => &.{"text"},
        .thinking => &.{"thinking"},
        .signature => &.{"signature"},
        .data => &.{"data"},
        .model => &.{"model"},
        .stop_reason => &.{"stop_reason"},
        .refusal => &.{"refusal"},
        .refusal_category => &.{ "refusal", "category" },
        .refusal_explanation => &.{ "refusal", "explanation" },
        .reason => &.{"reason"},
    };
}

const max_path = 3;
const max_key_bytes = 32;

const Member = struct {
    count: u8 = 0,
    kind: json.Kind = .literal,
    literal: ?json.Literal = null,
    start: u64 = 0,
    range: Range = .{ .start = 0, .length = 0 },
    digits: json.Digits = .plain,
    integer: ?u64 = null,
    text: [json.max_text_bytes]u8 = undefined,
    text_len: ?u8 = null,

    fn decoded(self: *const Member) ?[]const u8 {
        if (self.kind != .string) return null;
        return self.text[0..(self.text_len orelse return null)];
    }

    fn plainCount(self: *const Member) ?u64 {
        if (self.count != 1 or self.kind != .number) return null;
        return json.plainCount(self.digits, self.integer);
    }
};

const Scan = struct {
    const unmatched: u8 = 0xff;

    keys: [max_path + 1][max_key_bytes]u8 = undefined,
    key_len: [max_path + 1]u8 = @splat(unmatched),
    current: [max_path + 1]?Slot = @splat(null),
    values: std.enums.EnumArray(Slot, Member) = .initFill(.{}),

    pub fn key(self: *Scan, reader: *const json.Reader, depth: u8) void {
        if (depth == 0 or depth > max_path) return;
        const text = reader.text() orelse {
            self.key_len[depth] = unmatched;
            return;
        };
        if (text.len > max_key_bytes) {
            self.key_len[depth] = unmatched;
            return;
        }
        @memcpy(self.keys[depth][0..text.len], text);
        self.key_len[depth] = @intCast(text.len);
    }

    pub fn begin(self: *Scan, reader: *const json.Reader, kind: json.Kind, depth: u8) void {
        if (depth == 0 or depth > max_path) return;
        if (reader.inArray(depth)) self.key_len[depth] = unmatched;
        const slot = self.slotAt(depth) orelse {
            self.current[depth] = null;
            return;
        };
        self.current[depth] = slot;
        const member = self.values.getPtr(slot);
        member.count +|= 1;
        member.kind = kind;
        member.start = reader.offset;
        member.literal = null;
    }

    pub fn end(self: *Scan, reader: *const json.Reader, kind: json.Kind, depth: u8) void {
        if (depth == 0 or depth > max_path) return;
        const slot = self.current[depth] orelse return;
        self.current[depth] = null;
        const member = self.values.getPtr(slot);
        member.kind = kind;
        switch (kind) {
            .string => {
                member.range = reader.string();
                member.text_len = null;
                if (reader.text()) |text| {
                    @memcpy(member.text[0..text.len], text);
                    member.text_len = @intCast(text.len);
                }
            },
            .number => {
                member.range = .{ .start = member.start, .length = reader.offset - member.start };
                member.digits = reader.digits;
                member.integer = reader.integer;
            },
            .literal => {
                member.range = .{ .start = member.start, .length = reader.offset + 1 - member.start };
                member.literal = reader.literalValue();
            },
            .object, .array => member.range = .{ .start = member.start, .length = reader.offset + 1 - member.start },
        }
    }

    fn slotAt(self: *const Scan, depth: u8) ?Slot {
        inline for (@typeInfo(Slot).@"enum".field_names) |name| {
            const slot: Slot = @field(Slot, name);
            const path = comptime pathOf(slot);
            if (path.len == depth and self.matches(path)) return slot;
        }
        return null;
    }

    fn matches(self: *const Scan, path: []const []const u8) bool {
        for (path, 1..) |name, depth| {
            const length = self.key_len[depth];
            if (length == unmatched or length != name.len) return false;
            if (!std.mem.eql(u8, self.keys[depth][0..length], name)) return false;
        }
        return true;
    }
};

const reasonError = codec_abi.reasonError;

fn reasonOf(err: anyerror) Reason {
    @setEvalBranchQuota(100_000);
    inline for (@typeInfo(Reason).@"enum".field_names) |name| {
        const reason = @field(Reason, name);
        if (err == reasonError(reason)) return reason;
    }
    return .malformed_provider_output;
}

fn required(scan: *const Scan, slot: Slot) anyerror!*const Member {
    const member = scan.values.getPtrConst(slot);
    return switch (member.count) {
        0 => reasonError(.missing_provider_field),
        1 => member,
        else => reasonError(.duplicate_json_field),
    };
}

fn optional(scan: *const Scan, slot: Slot) anyerror!?*const Member {
    const member = scan.values.getPtrConst(slot);
    return switch (member.count) {
        0 => null,
        1 => member,
        else => reasonError(.duplicate_json_field),
    };
}

fn contents(scan: *const Scan, slot: Slot) anyerror!Range {
    const member = try required(scan, slot);
    if (member.kind != .string) return reasonError(.expected_json_string);
    return member.range;
}

fn expectIndex(scan: *const Scan, slot: Slot, expected: u64) anyerror!void {
    const member = try required(scan, slot);
    if (member.plainCount() != expected) return reasonError(.invalid_provider_index);
}

fn rangeBytes(data: []const u8, range: Range) []const u8 {
    return data[@intCast(range.start)..][0..@intCast(range.length)];
}

const EventType = enum { message_start, content_block_start, content_block_delta, content_block_stop, message_delta, message_stop, @"error", ping };
const BlockType = enum { text, thinking, redacted_thinking, tool_use };

const Phase = enum(u8) {
    before_start,
    started,
    in_block,
    between_blocks,
    stopping,
    stopped,

    fn next(phase: Phase, event: EventType) ?Phase {
        return switch (phase) {
            .before_start => if (event == .message_start) .started else null,
            .started, .between_blocks => switch (event) {
                .content_block_start => .in_block,
                .message_delta => .stopping,
                else => null,
            },
            .in_block => switch (event) {
                .content_block_delta => .in_block,
                .content_block_stop => .between_blocks,
                else => null,
            },
            .stopping => if (event == .message_stop) .stopped else null,
            .stopped => null,
        };
    }
};

fn invalidText(reason: Reason) []const u8 {
    @setEvalBranchQuota(100_000);
    return switch (reason) {
        inline else => |known| std.fmt.comptimePrint("{{\"type\":\"rui.invalid\",\"reason\":\"{s}\"}}", .{@tagName(known)}),
    };
}

fn violation(stream: *Stream, out: *codec_abi.Normalized, reason: Reason) void {
    out.* = .{ .discard = stream.phase == .in_block };
    if (out.discard) stream.document = 0;
    out.literal(invalidText(reason));
}

fn emitLiteral(stream: *Stream, out: *codec_abi.Normalized, bytes: []const u8) void {
    out.literal(bytes);
    stream.document += bytes.len;
}

fn emitCopy(stream: *Stream, out: *codec_abi.Normalized, range: Range) void {
    if (range.length == 0) return;
    out.copy(range);
    stream.document += range.length;
}

fn orderError(stream: *const Stream) anyerror {
    return reasonError(if (stream.phase == .stopped) .late_provider_output else .contradictory_provider_output);
}

pub fn normalize(stream: *Stream, scratch: *InterpretScratch, data: []const u8, out: *codec_abi.Normalized) void {
    out.* = .{};
    out.whole = normalizeEvent(stream, scratch, data, out) catch |err| blk: {
        violation(stream, out, reasonOf(err));
        break :blk true;
    };
}

fn normalizeEvent(stream: *Stream, scratch: *InterpretScratch, data: []const u8, out: *codec_abi.Normalized) anyerror!bool {
    scratch.scan = .{};
    try scratch.reader.read(data, &scratch.scan);
    const scan = &scratch.scan;
    const type_member = try required(scan, .type);
    if (type_member.kind != .string) return reasonError(.expected_json_string);
    const event = std.meta.stringToEnum(EventType, type_member.decoded() orelse return false) orelse return false;
    switch (event) {
        .ping => return false,
        .message_start => {
            try messageStart(stream, scan, data);
            return false;
        },
        .content_block_start => {
            try blockStart(stream, scan, data, out);
            return false;
        },
        .content_block_delta => {
            try blockDelta(stream, scan, data, out);
            return false;
        },
        .content_block_stop => return blockStop(stream, scan, out),
        .message_delta => {
            try messageDelta(stream, scan, data);
            return false;
        },
        .message_stop => return messageStop(stream, &scratch.tail, out),
        .@"error" => {
            out.discard = stream.phase == .in_block;
            if (out.discard) stream.document = 0;
            out.copy(.{ .start = 0, .length = data.len });
            return true;
        },
    }
}

fn messageStart(stream: *Stream, scan: *const Scan, data: []const u8) anyerror!void {
    const next = stream.phase.next(.message_start) orelse return orderError(stream);
    const id = try contents(scan, .message_id);
    if (id.length == 0) return reasonError(.empty_provider_identity);
    if (id.length > max_id_bytes) return reasonError(.provider_value_too_long);
    const model = try contents(scan, .message_model);
    if (model.length == 0) return reasonError(.empty_provider_identity);
    if (model.length > codec_abi.max_model_bytes) return reasonError(.provider_value_too_long);
    stream.id.set(rangeBytes(data, id));
    stream.model.set(rangeBytes(data, model));
    stream.input = (try optionalCount(scan, .message_input));
    stream.cache_write = try optionalCount(scan, .message_cache_write);
    stream.cache_read = try optionalCount(scan, .message_cache_read);
    stream.phase = next;
}

fn optionalCount(scan: *const Scan, slot: Slot) anyerror!?u64 {
    const member = (try optional(scan, slot)) orelse return null;
    return member.plainCount();
}

fn blockStart(stream: *Stream, scan: *const Scan, data: []const u8, out: *codec_abi.Normalized) anyerror!void {
    const next = stream.phase.next(.content_block_start) orelse return orderError(stream);
    try expectIndex(scan, .index, stream.next_index);
    const block_member = try required(scan, .block_type);
    if (block_member.kind != .string) return reasonError(.expected_json_string);
    const kind = std.meta.stringToEnum(BlockType, block_member.decoded() orelse return reasonError(.unsupported_content_block)) orelse return reasonError(.unsupported_content_block);
    switch (kind) {
        .text => {
            const body = try contents(scan, .block_text);
            emitLiteral(stream, out, "{\"type\":\"text\",\"text\":\"");
            emitCopy(stream, out, body);
        },
        .thinking => {
            const body = try contents(scan, .block_thinking);
            emitLiteral(stream, out, "{\"type\":\"thinking\",\"thinking\":\"");
            emitCopy(stream, out, body);
        },
        .redacted_thinking => {
            _ = try contents(scan, .block_data);
            const block = scan.values.getPtrConst(.content_block);
            emitCopy(stream, out, block.range);
        },
        .tool_use => {
            const id = try contents(scan, .block_id);
            const name = try contents(scan, .block_name);
            if (id.length == 0 or name.length == 0) return reasonError(.empty_provider_identity);
            emitLiteral(stream, out, "{\"type\":\"tool_use\",\"id\":\"");
            emitCopy(stream, out, id);
            emitLiteral(stream, out, "\",\"name\":\"");
            emitCopy(stream, out, name);
            emitLiteral(stream, out, "\",\"input_json\":\"");
        },
    }
    stream.block = kind;
    stream.block_index = stream.next_index;
    stream.signature = false;
    stream.arguments = 0;
    stream.phase = next;
    _ = data;
}

fn blockDelta(stream: *Stream, scan: *const Scan, data: []const u8, out: *codec_abi.Normalized) anyerror!void {
    stream.phase = stream.phase.next(.content_block_delta) orelse return orderError(stream);
    try expectIndex(scan, .index, stream.block_index);
    const type_member = try required(scan, .delta_type);
    if (type_member.kind != .string) return reasonError(.expected_json_string);
    const delta = type_member.decoded() orelse return reasonError(.unsupported_content_block);
    if (std.mem.eql(u8, delta, "citations_delta")) return reasonError(.unsupported_annotation);
    switch (stream.block) {
        .text => {
            if (!std.mem.eql(u8, delta, "text_delta")) return reasonError(.unsupported_content_block);
            emitCopy(stream, out, try contents(scan, .delta_text));
        },
        .thinking => {
            if (std.mem.eql(u8, delta, "thinking_delta")) {
                emitCopy(stream, out, try contents(scan, .delta_thinking));
            } else if (std.mem.eql(u8, delta, "signature_delta")) {
                const body = try contents(scan, .delta_signature);
                if (!stream.signature) emitLiteral(stream, out, "\",\"signature\":\"");
                emitCopy(stream, out, body);
                stream.signature = true;
            } else return reasonError(.unsupported_content_block);
        },
        .tool_use => {
            if (!std.mem.eql(u8, delta, "input_json_delta")) return reasonError(.unsupported_content_block);
            const body = try contents(scan, .delta_partial_json);
            emitCopy(stream, out, body);
            stream.arguments += body.length;
        },
        .redacted_thinking => return reasonError(.unsupported_content_block),
    }
    _ = data;
}

fn blockStop(stream: *Stream, scan: *const Scan, out: *codec_abi.Normalized) anyerror!bool {
    const next = stream.phase.next(.content_block_stop) orelse return orderError(stream);
    try expectIndex(scan, .index, stream.block_index);
    switch (stream.block) {
        .text => emitLiteral(stream, out, "\"}"),
        .thinking => {
            if (!stream.signature) return reasonError(.missing_provider_field);
            emitLiteral(stream, out, "\"}");
        },
        .redacted_thinking => {},
        .tool_use => emitLiteral(stream, out, if (stream.arguments == 0) "{}\"}" else "\"}"),
    }
    stream.document = 0;
    stream.next_index += 1;
    stream.phase = next;
    return true;
}

fn messageDelta(stream: *Stream, scan: *const Scan, data: []const u8) anyerror!void {
    const next = stream.phase.next(.message_delta) orelse return orderError(stream);
    const stop_member = try required(scan, .delta_stop_reason);
    if (stop_member.kind != .string) return reasonError(.expected_json_string);
    const word = stop_member.decoded() orelse "";
    const stop: Stop = switch (std.meta.stringToEnum(Stop, word) orelse .other) {
        .none => .other,
        else => |known| known,
    };
    var details: @FieldType(Stream, "details") = .{};
    if (stop == .refusal) {
        details.category = try detailCopy(Buffer(max_category_bytes), data, scan, .stop_details_category);
        details.explanation = try detailCopy(Buffer(max_explanation_bytes), data, scan, .stop_details_explanation);
    }
    stream.stop = stop;
    stream.output = try optionalCount(scan, .usage_output);
    stream.details = details;
    stream.phase = next;
}

fn detailCopy(comptime Buf: type, data: []const u8, scan: *const Scan, slot: Slot) anyerror!?Buf {
    const member = (try optional(scan, slot)) orelse return null;
    if (member.kind == .literal and member.literal == .null_value) return null;
    if (member.kind != .string) return reasonError(.expected_json_string);
    if (member.range.length > Buf.capacity) return reasonError(.provider_value_too_long);
    var copy: Buf = .{};
    copy.set(rangeBytes(data, member.range));
    return copy;
}

fn messageStop(stream: *Stream, tail: *[max_completed_bytes]u8, out: *codec_abi.Normalized) anyerror!bool {
    const next = stream.phase.next(.message_stop) orelse return orderError(stream);
    var writer: std.Io.Writer = .fixed(tail);
    writeCompleted(stream, &writer) catch return reasonError(.provider_value_too_long);
    out.literal(writer.buffered());
    stream.document = 0;
    stream.phase = next;
    return true;
}

fn writeCompleted(stream: *const Stream, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("{\"type\":\"rui.completed\",\"id\":\"");
    try writer.writeAll(stream.id.slice());
    try writer.writeAll("\",\"model\":\"");
    try writer.writeAll(stream.model.slice());
    try writer.print("\",\"stop_reason\":\"{t}\"", .{stream.stop});
    if (stream.stop == .refusal) {
        try writer.writeAll(",\"refusal\":{\"category\":");
        try writeDetail(writer, stream.details.category);
        try writer.writeAll(",\"explanation\":");
        try writeDetail(writer, stream.details.explanation);
        try writer.writeAll("}");
    }
    try writer.writeAll(",\"usage\":{\"input_tokens\":");
    try writeCount(writer, stream.input);
    try writer.writeAll(",\"cache_creation_input_tokens\":");
    try writeCount(writer, stream.cache_write);
    try writer.writeAll(",\"cache_read_input_tokens\":");
    try writeCount(writer, stream.cache_read);
    try writer.writeAll(",\"output_tokens\":");
    try writeCount(writer, stream.output);
    try writer.writeAll("}}");
}

fn writeDetail(writer: *std.Io.Writer, detail: anytype) std.Io.Writer.Error!void {
    if (detail) |copy| {
        try writer.writeAll("\"");
        try writer.writeAll(copy.slice());
        try writer.writeAll("\"");
    } else try writer.writeAll("null");
}

fn writeCount(writer: *std.Io.Writer, count: ?u64) std.Io.Writer.Error!void {
    if (count) |value| try writer.print("{d}", .{value}) else try writer.writeAll("null");
}

pub const InterpretScratch = struct {
    reader: json.Reader = undefined,
    scan: Scan = .{},
    tail: [max_completed_bytes]u8 = undefined,
};

const Verdict = @FieldType(codec_abi.Event, "what");

pub fn interpretEvent(stream: *Stream, scratch: *InterpretScratch, data: []const u8) codec_abi.Event {
    var at: codec_abi.At = .{ .stage = .event, .output_index = null };
    const what = verdict(stream.operation, scratch, data, &at) catch |err| return .{ .at = at, .what = .{ .failed = .{
        .reason = reasonOf(err),
        .refusal = null,
        .report = .{ .code = null, .message = null },
    } } };
    return .{ .at = at, .what = what };
}

fn verdict(operation: codec_abi.Operation, scratch: *InterpretScratch, data: []const u8, at: *codec_abi.At) anyerror!Verdict {
    scratch.scan = .{};
    try scratch.reader.read(data, &scratch.scan);
    const scan = &scratch.scan;
    const type_member = try required(scan, .type);
    if (type_member.kind != .string) return reasonError(.expected_json_string);
    const type_text = type_member.decoded() orelse return reasonError(.unsupported_event_type);
    if (std.mem.eql(u8, type_text, "rui.completed")) return completed(data, scan, at);
    if (std.mem.eql(u8, type_text, "rui.invalid")) {
        const member = try required(scan, .reason);
        const tag = member.decoded() orelse return reasonError(.malformed_provider_output);
        return reasonError(std.meta.stringToEnum(Reason, tag) orelse return reasonError(.malformed_provider_output));
    }
    if (std.mem.eql(u8, type_text, "error")) return streamError(data, scan, at);
    const block = std.meta.stringToEnum(BlockType, type_text) orelse return reasonError(.unsupported_event_type);
    at.stage = .item;
    return switch (block) {
        .text => item(data, .message, @splat(zero_range)),
        .thinking, .redacted_thinking => item(data, .reasoning, @splat(zero_range)),
        .tool_use => blk: {
            if (operation == .compaction) return reasonError(.unsupported_provider_output);
            const name = try contents(scan, .name);
            const id = try contents(scan, .id);
            const arguments = try contents(scan, .input_json);
            break :blk item(data, .function_call, .{ name, id, arguments });
        },
    };
}

fn item(data: []const u8, kind: codec_abi.OutputKind, call: [3]Range) Verdict {
    return .{ .item = .{
        .kind = kind,
        .phase = .unphased,
        .answer_phase = .unphased,
        .omit_reasoning_text = false,
        .whole = .{ .start = 0, .length = data.len },
        .id = null,
        .call = call,
        .members = .{ .offset = 0, .scope = .item, .kind = kind, .phase = .unphased, .array = .none, .text = .{ .start = 0, .length = 0 } },
    } };
}

fn completed(data: []const u8, scan: *const Scan, at: *codec_abi.At) anyerror!Verdict {
    at.* = .{ .stage = .response, .output_index = null };
    const stop = try required(scan, .stop_reason);
    if (stop.kind != .string) return reasonError(.expected_json_string);
    const word = stop.decoded() orelse "";
    if (std.mem.eql(u8, word, "refusal")) {
        return .{ .failed = .{
            .reason = .reported_provider_failure,
            .refusal = .policy,
            .report = .{ .code = report(try optionalRange(scan, .refusal_category)), .message = report(try optionalRange(scan, .refusal_explanation)) },
        } };
    }
    const ending: codec_abi.Ending = if (std.mem.eql(u8, word, "max_tokens")) .length_limit else .whole;
    if (std.mem.eql(u8, word, "model_context_window_exceeded")) return failure(.context_overflow);
    if (std.mem.eql(u8, word, "schema_enforcement_failed")) {
        return .{ .failed = .{
            .reason = .reported_provider_failure,
            .refusal = null,
            .report = .{ .code = report(stop.range), .message = null },
        } };
    }
    if (ending == .whole and !std.mem.eql(u8, word, "end_turn") and !std.mem.eql(u8, word, "tool_use")) return failure(.unsupported_response_status);
    const id = try contents(scan, .id);
    if (id.length == 0) return reasonError(.empty_provider_identity);
    const model = try contents(scan, .model);
    const usage = try required(scan, .usage);
    if (usage.kind != .object) return reasonError(.unexpected_json_delimiter);
    _ = data;
    return .{ .completed = .{
        .ending = ending,
        .check = null,
        .response_id = id,
        .served_model = if (model.length == 0) null else model,
        .output = .{ .offset = 0, .scope = .output, .kind = .message, .phase = .unphased, .array = .none, .text = .{ .start = 0, .length = 0 } },
        .usage = .{ .report = .{ .whole = usage.range, .counts = usageCounts(scan) } },
    } };
}

fn failure(reason: Reason) Verdict {
    return .{ .failed = .{ .reason = reason, .refusal = null, .report = .{ .code = null, .message = null } } };
}

fn usageCounts(scan: *const Scan) ?codec_abi.Usage {
    const input = scan.values.getPtrConst(.usage_input).plainCount() orelse return null;
    const cache_write = scan.values.getPtrConst(.usage_cache_write).plainCount() orelse return null;
    const cache_read = scan.values.getPtrConst(.usage_cache_read).plainCount() orelse return null;
    const output = scan.values.getPtrConst(.usage_output).plainCount() orelse return null;
    return .{ .uncached = input, .cache_read = cache_read, .cache_write = cache_write, .output = output };
}

fn optionalRange(scan: *const Scan, slot: Slot) anyerror!?Range {
    const member = (try optional(scan, slot)) orelse return null;
    if (member.kind == .literal and member.literal == .null_value) return null;
    if (member.kind != .string) return reasonError(.expected_json_string);
    return member.range;
}

fn report(range: ?Range) ?codec_abi.ReportRange {
    const value = range orelse return null;
    return .{ .escape = .json_string_v1, .start = value.start, .length = value.length };
}

fn streamError(data: []const u8, scan: *const Scan, at: *codec_abi.At) anyerror!Verdict {
    at.* = .{ .stage = .event, .output_index = null };
    const kind = try contents(scan, .error_type);
    const message = try optionalRange(scan, .error_message);
    const code: ?[]const u8 = if (scan.values.getPtrConst(.error_code).decoded()) |text| text else null;
    const outcome = errorOutcome(rangeBytes(data, kind), code, if (message) |range| rangeBytes(data, range) else "");
    return .{ .failed = .{
        .reason = if (outcome.overflow) .context_overflow else .reported_provider_failure,
        .refusal = outcome.refusal,
        .report = .{ .code = report(kind), .message = report(message) },
    } };
}

const Outcome = struct { overflow: bool = false, refusal: ?codec_abi.Refusal = null };

fn errorOutcome(kind: []const u8, code: ?[]const u8, message: []const u8) Outcome {
    if (std.mem.eql(u8, kind, "rate_limit_error")) {
        if (code) |text| if (std.mem.eql(u8, text, "enforced_spend_limit_reached")) return .{ .refusal = .quota };
        return .{};
    }
    if (std.mem.eql(u8, kind, "billing_error")) return .{ .refusal = .quota };
    if (std.mem.eql(u8, kind, "not_found_error") and std.mem.startsWith(u8, message, "model: ")) return .{ .refusal = .model_unavailable };
    if (std.mem.eql(u8, kind, "invalid_request_error") and std.mem.startsWith(u8, message, "prompt is too long")) return .{ .overflow = true };
    return .{};
}

pub fn nextMember(document: []const u8, cursor: *codec_abi.Cursor) ?codec_abi.Member {
    switch (cursor.scope) {
        .output => return null,
        .part => {
            cursor.scope = .item;
            return .part_end;
        },
        .item, .array => {},
    }
    const variant = blockType(document) orelse return null;
    while (nextKey(document, cursor.offset)) |found| {
        cursor.offset = found.end;
        const name = rangeBytes(document, found.key);
        switch (variant) {
            .text => {
                if (std.mem.eql(u8, name, "type")) continue;
                if (std.mem.eql(u8, name, "text")) return partOf(cursor, document, found, .output_text);
            },
            .thinking => if (std.mem.eql(u8, name, "thinking")) return partOf(cursor, document, found, .reasoning_text),
            .tool_use => if (std.mem.eql(u8, name, "type") or std.mem.eql(u8, name, "id") or std.mem.eql(u8, name, "name") or std.mem.eql(u8, name, "input_json")) continue,
            .redacted_thinking => {},
        }
        return .{ .bag = .{ .start = found.start, .length = found.end - found.start } };
    }
    return null;
}

fn partOf(cursor: *codec_abi.Cursor, document: []const u8, found: Found, kind: codec_abi.PartKind) codec_abi.Member {
    cursor.scope = .part;
    return .{ .part = .{ .array = .content, .kind = kind, .text = json.stringAt(document, @intCast(found.value)).contents } };
}

const BlockVariant = enum { text, thinking, redacted_thinking, tool_use };

fn blockType(document: []const u8) ?BlockVariant {
    var offset: u64 = 0;
    while (nextKey(document, offset)) |found| {
        offset = found.end;
        if (!std.mem.eql(u8, rangeBytes(document, found.key), "type")) continue;
        const value = json.stringAt(document, @intCast(found.value)).contents;
        return std.meta.stringToEnum(BlockVariant, rangeBytes(document, value));
    }
    return null;
}

const Found = struct { start: u64, key: Range, value: u64, end: u64 };

const zero_range: Range = .{ .start = 0, .length = 0 };

fn nextKey(document: []const u8, from: u64) ?Found {
    var at: usize = @intCast(from);
    while (at < document.len and document[at] != '"' and document[at] != '}') at += 1;
    if (at >= document.len or document[at] == '}') return null;
    const key = json.stringAt(document, at);
    var value = json.skipSpace(document, key.end);
    value = json.skipSpace(document, value + 1);
    const end = json.valueEnd(document, value);
    return .{ .start = at, .key = key.contents, .value = value, .end = end };
}

pub fn hostedCall(document: []const u8, item_value: *const codec_abi.OutputItem) codec_abi.HostedCall {
    _ = .{ document, item_value };
    unreachable;
}

pub fn nextHostedTarget(document: []const u8, call: *const codec_abi.HostedCall, cursor: *codec_abi.HostedCursor) ?codec_abi.Range {
    _ = .{ document, call, cursor };
    unreachable;
}

pub const ClassifyScratch = struct {
    reader: json.Reader = undefined,
    scan: Scan = .{},
};

pub fn classify(scratch: *ClassifyScratch, body: []const u8, out: *codec_abi.ErrorBody) void {
    out.* = .{ .context_overflow = false, .refusal = null, .resets_at = null, .report = .{ .code = null, .message = null } };
    scratch.scan = .{};
    scratch.reader.read(body, &scratch.scan) catch return;
    const kind = contents(&scratch.scan, .error_type) catch return;
    const message = optionalRange(&scratch.scan, .error_message) catch return;
    const code: ?[]const u8 = if (scratch.scan.values.getPtrConst(.error_code).decoded()) |text| text else null;
    const outcome = errorOutcome(rangeBytes(body, kind), code, if (message) |range| rangeBytes(body, range) else "");
    out.context_overflow = outcome.overflow;
    out.refusal = outcome.refusal;
    out.report = .{ .code = report(kind), .message = report(message) };
}

const start_message = "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-x\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":10,\"cache_creation_input_tokens\":2,\"cache_read_input_tokens\":3,\"output_tokens\":1}}}";

test "MSG-10 a block's fragments never exceed the raw events it came from" {
    const events = [_][]const u8{
        start_message,
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hel\"}}",
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"lo\"}}",
        "{\"type\":\"content_block_stop\",\"index\":0}",
    };
    var raw_bytes: usize = 0;
    var fragment_bytes: usize = 0;
    var stream = begin(.assistant_response);
    var scratch: InterpretScratch = .{};
    for (events) |raw| {
        var normalized: codec_abi.Normalized = .{};
        normalize(&stream, &scratch, raw, &normalized);
        raw_bytes += raw.len;
        for (normalized.slice()) |fragment| fragment_bytes += switch (fragment) {
            .literal => |literal| literal.len,
            .copy => |range| range.length,
        };
    }
    try std.testing.expect(fragment_bytes <= raw_bytes);
}

test "MSG-18 a Host summary stream keeps its text and refuses a tool call, which an answer accepts" {
    const call = "{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"bash\",\"input_json\":\"{}\"}";
    const text = "{\"type\":\"text\",\"text\":\"the summary\"}";
    for ([_]codec_abi.Operation{ .assistant_response, .compaction }) |operation| {
        var stream = begin(operation);
        var scratch: InterpretScratch = .{};
        try std.testing.expect(interpretEvent(&stream, &scratch, text).what == .item);
        const event = interpretEvent(&stream, &scratch, call);
        switch (operation) {
            .assistant_response => try std.testing.expect(event.what == .item),
            .compaction => try std.testing.expectEqual(Reason.unsupported_provider_output, event.what.failed.reason),
        }
    }
}

const Step = struct {
    header: codec_abi.ItemHeader,
    strings: [codec_abi.max_handles][]const u8,
};

const no_strings: [codec_abi.max_handles][]const u8 = .{ "", "", "" };

fn step(value: codec_abi.Item, handles: u8, strings: [codec_abi.max_handles][]const u8) Step {
    return .{ .header = .{ .item = value, .handles = handles }, .strings = strings };
}

fn settingsItem(output_limit: u32) codec_abi.Item {
    return .{ .settings = .{ .effort = null, .session_affinity = @splat(0), .output_limit = output_limit, .model_length = 0 } };
}

fn encodeSteps(encoder: *Encoder, steps: []const Step, out: *std.Io.Writer) !void {
    for (steps) |*one| {
        var pieces: codec_abi.Pieces = .{ .len = 0 };
        try encoder.encodeItem(&one.header, &pieces);
        for (pieces.slice()) |piece| switch (piece) {
            .literal => |bytes| try out.writeAll(bytes),
            .content => |content| try out.writeAll(one.strings[content.handle]),
            .object => |handle| try out.writeAll(one.strings[handle]),
            .base64 => |handle| {
                var buffer: [64]u8 = undefined;
                try out.writeAll(std.base64.standard.Encoder.encode(&buffer, one.strings[handle]));
            },
        };
    }
}

fn expectEncoding(steps: []const Step, expected: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    var encoder: Encoder = .{ .carry = initial(null) };
    try encodeSteps(&encoder, steps, &out);
    try std.testing.expectEqualStrings(expected, out.buffered());
}

const request_steps = [_]Step{
    step(settingsItem(4096), 0b1, .{ "claude-x", "", "" }),
    step(.{ .operation = .high }, 0, no_strings),
    step(.{ .message = .instruction }, 0b1, .{ "be brief", "", "" }),
    step(.history_start, 0, no_strings),
    step(.{ .message = .user }, 0b1, .{ "hi", "", "" }),
    step(.{ .output_open = .{ .kind = .reasoning, .phase = .unphased, .omit_reasoning_text = false } }, 0, no_strings),
    step(.{ .output_part = .{ .array = .content, .kind = .reasoning_text } }, 0b1, .{ "think", "", "" }),
    step(.output_close, 0b1, .{ "\"type\":\"thinking\",\"signature\":\"sig\"", "", "" }),
    step(.{ .output_open = .{ .kind = .function_call, .phase = .unphased, .omit_reasoning_text = false } }, 0b111, .{ "lookup", "toolu_1", "{\"q\":1}" }),
    step(.output_close, 0, no_strings),
    step(.tool_result, 0b11, .{ "toolu_1", "42", "" }),
    step(.{ .output_open = .{ .kind = .message, .phase = .final_answer, .omit_reasoning_text = false } }, 0, no_strings),
    step(.{ .output_part = .{ .array = .content, .kind = .output_text } }, 0b1, .{ "done", "", "" }),
    step(.output_close, 0, no_strings),
    step(.tools_start, 0, no_strings),
    step(.tool, 0b111, .{ "lookup", "Look up", "{\"type\":\"object\"}" }),
    step(.text_format, 0b1, .{ "{\"type\":\"object\"}", "", "" }),
    step(.request_end, 0, no_strings),
};

test "MSG-11 the widest elements fit the piece budget, and each writes its expected pieces" {
    var encoder: Encoder = .{ .carry = initial(null) };
    var pieces: codec_abi.Pieces = .{ .len = 0 };
    try encoder.encodeItem(&.{ .item = settingsItem(1), .handles = 0b1 }, &pieces);
    try encoder.encodeItem(&.{ .item = .history_start, .handles = 0 }, &pieces);
    try encoder.encodeItem(&.{ .item = .{ .message = .user }, .handles = 0b1 }, &pieces);
    try encoder.encodeItem(&.{ .item = .{ .output_open = .{ .kind = .function_call, .phase = .unphased, .omit_reasoning_text = false } }, .handles = 0b111 }, &pieces);
    try std.testing.expectEqual(@as(u8, 8), pieces.len);
    try encoder.encodeItem(&.{ .item = .output_close, .handles = 0 }, &pieces);
    try encoder.encodeItem(&.{ .item = .{ .message = .user }, .handles = 0b11 }, &pieces);
    try std.testing.expectEqual(@as(u8, 7), pieces.len);
}

const image_steps = [_]Step{
    step(settingsItem(1), 0b1, .{ "m", "", "" }),
    step(.history_start, 0, no_strings),
    step(.{ .image_message_open = .user }, 0, no_strings),
    step(.input_text, 0b1, .{ "look", "", "" }),
    step(.{ .input_image = .png }, 0b1, .{ "ab", "", "" }),
    step(.input_text, 0b1, .{ "again", "", "" }),
    step(.image_message_close, 0, no_strings),
    step(.tools_start, 0, no_strings),
    step(.request_end, 0, no_strings),
};

fn expectResumes(steps: []const Step) !void {
    var full_buffer: [4096]u8 = undefined;
    var full: std.Io.Writer = .fixed(&full_buffer);
    var whole: Encoder = .{ .carry = initial(null) };
    try encodeSteps(&whole, steps, &full);

    var checked: usize = 0;
    for (0..steps.len + 1) |cut| {
        var first_buffer: [4096]u8 = undefined;
        var first_out: std.Io.Writer = .fixed(&first_buffer);
        var first: Encoder = .{ .carry = initial(null) };
        try encodeSteps(&first, steps[0..cut], &first_out);
        if (first.item != .none) continue;
        checked += 1;

        var second: Encoder = .{ .carry = first.carry, .effort = first.effort, .effort_seen = first.effort_seen };
        var rest_buffer: [4096]u8 = undefined;
        var rest: std.Io.Writer = .fixed(&rest_buffer);
        try encodeSteps(&second, steps[cut..], &rest);

        var joined: [4096]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&joined, "{s}{s}", .{ first_out.buffered(), rest.buffered() });
        try std.testing.expectEqualStrings(full.buffered(), bytes);
    }
    try std.testing.expect(checked > 4);
}

test "MSG-12 resuming at an element boundary writes what an uninterrupted encoding writes" {
    try expectResumes(&request_steps);
    try expectResumes(&image_steps);
}

test "MSG-13 a whole request encodes to its exact Messages body" {
    try expectEncoding(&request_steps, "{\"model\":\"claude-x\",\"max_tokens\":4096,\"stream\":true,\"cache_control\":{\"type\":\"ephemeral\"}," ++
        "\"system\":\"be brief\",\"messages\":[" ++
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}," ++
        "{\"role\":\"assistant\",\"content\":[{\"thinking\":\"think\",\"type\":\"thinking\",\"signature\":\"sig\"}," ++
        "{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"lookup\",\"input\":{\"q\":1}}]}," ++
        "{\"role\":\"user\",\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"toolu_1\",\"content\":\"42\"}]}," ++
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}]," ++
        "\"tools\":[{\"name\":\"lookup\",\"description\":\"Look up\",\"input_schema\":{\"type\":\"object\"}}]," ++
        "\"thinking\":{\"type\":\"adaptive\",\"display\":\"summarized\",\"block_binding\":{\"prefix_mismatch_behavior\":\"drop_block\"}},\"output_config\":{\"effort\":\"high\",\"format\":{\"type\":\"json_schema\",\"schema\":{\"type\":\"object\"}}}}");
}

test "the request headers ask for the stream, the API version and thinking binding controls" {
    var headers: codec_abi.Headers = .{ .count = 0 };
    requestHeaders(&.{ .effort = null, .session_affinity = @splat(0), .model_length = 0 }, &headers);
    const expected = [_][2][]const u8{
        .{ "accept", "text/event-stream" },
        .{ "anthropic-version", "2023-06-01" },
        .{ "anthropic-beta", "thinking-binding-controls-2026-08-01" },
    };
    try std.testing.expectEqual(expected.len, headers.count);
    for (expected, 0..) |entry, index| {
        try std.testing.expectEqualStrings(entry[0], @tagName(@as(RequestHeader, @fromBackingInt(headers.name(index)))));
        try std.testing.expectEqualStrings(entry[1], headers.value(index));
    }
}

test "the thinking member follows the effort, and at the model's default follows a replayed thinking block" {
    const adaptive = ",\"thinking\":{\"type\":\"adaptive\",\"display\":\"summarized\",\"block_binding\":{\"prefix_mismatch_behavior\":\"drop_block\"}}";
    const disabled = ",\"thinking\":{\"type\":\"disabled\"}";
    const reasoning_open = step(.{ .output_open = .{ .kind = .reasoning, .phase = .unphased, .omit_reasoning_text = false } }, 0, no_strings);
    const histories = [_][]const Step{
        &.{},
        &.{
            reasoning_open,
            step(.{ .output_part = .{ .array = .content, .kind = .reasoning_text } }, 0b1, .{ "think", "", "" }),
            step(.output_close, 0b1, .{ "\"type\":\"thinking\",\"signature\":\"sig\"", "", "" }),
        },
        &.{ reasoning_open, step(.output_close, 0b1, .{ "\"type\":\"redacted_thinking\",\"data\":\"X\"", "", "" }) },
    };
    const efforts = [_]?codec_abi.Effort{ null, .none, .low, .high };
    const expected = [efforts.len][histories.len]?[]const u8{
        .{ null, adaptive, adaptive },
        .{ disabled, disabled, disabled },
        .{ adaptive, adaptive, adaptive },
        .{ adaptive, adaptive, adaptive },
    };
    for (efforts, expected) |effort, row| {
        for (histories, row) |history, member| {
            var buffer: [4096]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            var first: Encoder = .{ .carry = initial(null) };
            try encodeSteps(&first, &.{
                step(settingsItem(1), 0b1, .{ "m", "", "" }),
                step(.{ .operation = effort }, 0, no_strings),
                step(.history_start, 0, no_strings),
                step(.{ .message = .user }, 0b1, .{ "hi", "", "" }),
            }, &out);
            try encodeSteps(&first, history, &out);
            var resumed: Encoder = .{ .carry = first.carry, .effort = first.effort, .effort_seen = first.effort_seen };
            var rest_buffer: [4096]u8 = undefined;
            var rest: std.Io.Writer = .fixed(&rest_buffer);
            try encodeSteps(&resumed, &.{
                step(.tools_start, 0, no_strings),
                step(.text_format, 0, no_strings),
            }, &rest);
            const written = rest.buffered();
            if (member) |bytes| {
                try std.testing.expect(std.mem.startsWith(u8, written, "]}]" ++ ",\"thinking\":"));
                try std.testing.expect(std.mem.startsWith(u8, written[3..], bytes));
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "\"thinking\":{"));
            } else try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, written, "\"thinking\":"));
        }
    }
}

test "MSG-14 a redacted thinking block replays whole, ahead of its tool call in one assistant message" {
    try expectEncoding(&.{
        step(settingsItem(1), 0b1, .{ "m", "", "" }),
        step(.history_start, 0, no_strings),
        step(.{ .output_open = .{ .kind = .reasoning, .phase = .unphased, .omit_reasoning_text = false } }, 0, no_strings),
        step(.output_close, 0b1, .{ "\"type\":\"redacted_thinking\",\"data\":\"X\"", "", "" }),
        step(.{ .output_open = .{ .kind = .function_call, .phase = .unphased, .omit_reasoning_text = false } }, 0b111, .{ "f", "t", "{}" }),
        step(.output_close, 0, no_strings),
        step(.tools_start, 0, no_strings),
        step(.request_end, 0, no_strings),
    }, "{\"model\":\"m\",\"max_tokens\":1,\"stream\":true,\"cache_control\":{\"type\":\"ephemeral\"}," ++
        "\"messages\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"redacted_thinking\",\"data\":\"X\"}," ++
        "{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"f\",\"input\":{}}]}]}");
}

test "MSG-15 an empty message writes nothing, and what the wire cannot take is declined" {
    var encoder: Encoder = .{ .carry = initial(null) };
    var pieces: codec_abi.Pieces = .{ .len = 0 };
    try encoder.encodeItem(&.{ .item = .{ .output_open = .{ .kind = .message, .phase = .final_answer, .omit_reasoning_text = false } }, .handles = 0 }, &pieces);
    try encoder.encodeItem(&.{ .item = .output_close, .handles = 0 }, &pieces);
    try std.testing.expectEqual(@as(u8, 0), pieces.len);

    try std.testing.expectError(error.Declined, encoder.encodeItem(&.{ .item = settingsItem(0), .handles = 0b1 }, &pieces));
    try std.testing.expectError(error.Declined, encoder.encodeItem(&.{ .item = .compaction_trigger, .handles = 0 }, &pieces));
    try std.testing.expectError(error.Declined, encoder.encodeItem(&.{ .item = .declare_open, .handles = 0 }, &pieces));
    try std.testing.expectError(error.Declined, encoder.encodeItem(&.{ .item = .web_search, .handles = 0 }, &pieces));
    for ([_]codec_abi.OutputKind{ .compaction, .reasoning_deadline, .current_time_reminder, .clock_call, .clock_call_output }) |kind| {
        try std.testing.expectError(error.Declined, encoder.encodeItem(&.{ .item = .{ .output_open = .{ .kind = kind, .phase = .unphased, .omit_reasoning_text = false } }, .handles = 0 }, &pieces));
    }
    try std.testing.expectError(error.Declined, encoder.encodeItem(&.{ .item = .text_format, .handles = 0b1 }, &pieces));
    for ([_]codec_abi.Item{ .{ .operation = .persistent }, .{ .effort_update = .persistent } }) |effort| {
        var persistent: Encoder = .{ .carry = initial(null) };
        try persistent.encodeItem(&.{ .item = effort, .handles = 0 }, &pieces);
        try std.testing.expectError(error.Declined, persistent.encodeItem(&.{ .item = .text_format, .handles = 0 }, &pieces));
    }
}

test "MSG-16 an HTTP error body classifies by the table the stream's error event uses" {
    var scratch: ClassifyScratch = undefined;
    var out: codec_abi.ErrorBody = undefined;

    const too_long = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 300000 tokens > 200000\"}}";
    classify(&scratch, too_long, &out);
    try std.testing.expect(out.context_overflow);
    try std.testing.expectEqual(@as(?codec_abi.Refusal, null), out.refusal);
    const code = out.report.code orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("invalid_request_error", too_long[@intCast(code.start)..][0..@intCast(code.length)]);

    const billing = "{\"type\":\"error\",\"error\":{\"type\":\"billing_error\",\"message\":\"Your credit balance is too low.\"}}";
    classify(&scratch, billing, &out);
    try std.testing.expect(!out.context_overflow);
    try std.testing.expectEqual(@as(?codec_abi.Refusal, .quota), out.refusal);

    const spend = "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"limit\",\"details\":{\"error_code\":\"enforced_spend_limit_reached\"}}}";
    classify(&scratch, spend, &out);
    try std.testing.expectEqual(@as(?codec_abi.Refusal, .quota), out.refusal);

    classify(&scratch, "{\"type\":\"other\"}", &out);
    try std.testing.expect(!out.context_overflow);
    try std.testing.expectEqual(@as(?codec_abi.Refusal, null), out.refusal);
    try std.testing.expectEqual(@as(?codec_abi.ReportRange, null), out.report.code);
}

fn streamProbes(comptime index: u8) [8][]const u8 {
    return .{
        "{\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-x\",\"content\":[],\"stop_reason\":null,\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}",
        std.fmt.comptimePrint("{{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}", .{index}),
        std.fmt.comptimePrint("{{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"text_delta\",\"text\":\"Hi\"}}}}", .{index}),
        std.fmt.comptimePrint("{{\"type\":\"content_block_stop\",\"index\":{d}}}", .{index}),
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":1}}",
        "{\"type\":\"message_stop\"}",
        "{\"type\":\"ping\"}",
        "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}",
    };
}

const probes_at_0 = streamProbes(0);
const probes_at_1 = streamProbes(1);
const accepted = "accepted";
const contradictory = "{\"type\":\"rui.invalid\",\"reason\":\"contradictory_provider_output\"}";
const late = "{\"type\":\"rui.invalid\",\"reason\":\"late_provider_output\"}";

fn streamOutcome(out: *const codec_abi.Normalized) []const u8 {
    for (out.slice()) |fragment| switch (fragment) {
        .literal => |bytes| if (std.mem.startsWith(u8, bytes, "{\"type\":\"rui.invalid\"")) return bytes,
        .copy => {},
    };
    return accepted;
}

test "MSG-17 the history opens once, at its start, and an instruction after it is a message in the array" {
    try expectEncoding(&.{
        step(settingsItem(1), 0b1, .{ "m", "", "" }),
        step(.history_start, 0, no_strings),
        step(.{ .message = .instruction }, 0b1, .{ "be brief", "", "" }),
        step(.tools_start, 0, no_strings),
        step(.request_end, 0, no_strings),
    }, "{\"model\":\"m\",\"max_tokens\":1,\"stream\":true,\"cache_control\":{\"type\":\"ephemeral\"}," ++
        "\"messages\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"be brief\"}]}]}");
}

test "CM-79 each stream event is accepted only in the phase that allows it, and any other names its order fault" {
    const Row = struct { prefix: []const []const u8, probes: *const [8][]const u8, expect: [8][]const u8 };
    const p = probes_at_0;
    const rows = [_]Row{
        .{ .prefix = &.{}, .probes = &probes_at_0, .expect = .{ accepted, contradictory, contradictory, contradictory, contradictory, contradictory, accepted, accepted } },
        .{ .prefix = &.{p[0]}, .probes = &probes_at_0, .expect = .{ contradictory, accepted, contradictory, contradictory, accepted, contradictory, accepted, accepted } },
        .{ .prefix = &.{ p[0], p[1] }, .probes = &probes_at_0, .expect = .{ contradictory, contradictory, accepted, accepted, contradictory, contradictory, accepted, accepted } },
        .{ .prefix = &.{ p[0], p[1], p[3] }, .probes = &probes_at_1, .expect = .{ contradictory, accepted, contradictory, contradictory, accepted, contradictory, accepted, accepted } },
        .{ .prefix = &.{ p[0], p[4] }, .probes = &probes_at_0, .expect = .{ contradictory, contradictory, contradictory, contradictory, contradictory, accepted, accepted, accepted } },
        .{ .prefix = &.{ p[0], p[4], p[5] }, .probes = &probes_at_0, .expect = .{ late, late, late, late, late, late, accepted, accepted } },
    };
    for (rows) |row| {
        for (row.expect, row.probes, 0..) |want, probe, column| {
            var stream = begin(.assistant_response);
            var scratch: InterpretScratch = .{};
            for (row.prefix) |event| {
                var out: codec_abi.Normalized = .{};
                normalize(&stream, &scratch, event, &out);
                try std.testing.expectEqualStrings(accepted, streamOutcome(&out));
            }
            var out: codec_abi.Normalized = .{};
            normalize(&stream, &scratch, probe, &out);
            std.testing.expectEqualStrings(want, streamOutcome(&out)) catch |err| {
                std.debug.print("CM-79 row prefix={d} column={d}\n", .{ row.prefix.len, column });
                return err;
            };
        }
    }
}

test "CM-85 an event is whole, ready to emit alone, exactly when it closes a block or the message or faults" {
    const text_start = "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}";
    const text_delta = "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}";
    const block_stop = "{\"type\":\"content_block_stop\",\"index\":0}";
    const message_delta = "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\",\"stop_sequence\":null},\"usage\":{\"output_tokens\":1}}";
    const message_stop = "{\"type\":\"message_stop\"}";
    const ping = "{\"type\":\"ping\"}";
    const error_event = "{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"busy\"}}";
    const malformed = "{\"type\":\"content_block_stop\",\"index\":0}{";
    const Event = struct { data: []const u8, outcome: []const u8, whole: bool };
    const sequences = [_][]const Event{
        &.{
            .{ .data = start_message, .outcome = accepted, .whole = false },
            .{ .data = ping, .outcome = accepted, .whole = false },
            .{ .data = text_start, .outcome = accepted, .whole = false },
            .{ .data = text_delta, .outcome = accepted, .whole = false },
            .{ .data = block_stop, .outcome = accepted, .whole = true },
            .{ .data = message_delta, .outcome = accepted, .whole = false },
            .{ .data = message_stop, .outcome = accepted, .whole = true },
            .{ .data = text_start, .outcome = late, .whole = true },
        },
        &.{
            .{ .data = start_message, .outcome = accepted, .whole = false },
            .{ .data = message_stop, .outcome = contradictory, .whole = true },
        },
        &.{
            .{ .data = start_message, .outcome = accepted, .whole = false },
            .{ .data = error_event, .outcome = accepted, .whole = true },
        },
    };
    for (sequences) |sequence| {
        var stream = begin(.assistant_response);
        var scratch: InterpretScratch = .{};
        for (sequence) |step_| {
            var out: codec_abi.Normalized = .{};
            normalize(&stream, &scratch, step_.data, &out);
            try std.testing.expectEqualStrings(step_.outcome, streamOutcome(&out));
            try std.testing.expectEqual(step_.whole, out.whole);
        }
    }
    var fault_stream = begin(.assistant_response);
    var fault_scratch: InterpretScratch = .{};
    var fault: codec_abi.Normalized = .{};
    normalize(&fault_stream, &fault_scratch, malformed, &fault);
    try std.testing.expect(!std.mem.eql(u8, accepted, streamOutcome(&fault)));
    try std.testing.expectEqual(true, fault.whole);
}

pub fn frameImport(arena: std.mem.Allocator, writer: *std.Io.Writer, model: []const u8, replies: []const import_transcript.Reply) codec_abi.FrameError!void {
    try writer.writeAll("data: {\"type\":\"message_start\",\"message\":{\"id\":\"imported\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[],\"stop_reason\":null,\"model\":");
    try std.json.Stringify.value(model, .{}, writer);
    try writer.writeAll("}}\n\n");
    var calls = false;
    for (replies, 0..) |reply, index| {
        try writer.print("data: {{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":", .{index});
        switch (reply) {
            .text => |text| {
                try writer.writeAll("{\"type\":\"text\",\"text\":\"\"}}\n\n");
                try blockDeltaFrame(writer, index, "text_delta", "text", text);
            },
            .reasoning => |bag| {
                // SSE: a line break would split the event.
                const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bag, .{}) catch |err|
                    return if (err == error.OutOfMemory) error.OutOfMemory else error.ForeignReasoning;
                if (value != .object) return error.ForeignReasoning;
                const kind = try bagText(value, "type");
                if (std.mem.eql(u8, kind, "redacted_thinking")) {
                    try std.json.Stringify.value(value, .{}, writer);
                    try writer.writeAll("}\n\n");
                } else if (std.mem.eql(u8, kind, "thinking")) {
                    const thinking = try bagText(value, "thinking");
                    const signature = try bagText(value, "signature");
                    try writer.writeAll("{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n");
                    if (thinking.len != 0) try blockDeltaFrame(writer, index, "thinking_delta", "thinking", thinking);
                    try blockDeltaFrame(writer, index, "signature_delta", "signature", signature);
                } else return error.ForeignReasoning;
            },
            .call => |call| {
                calls = true;
                try writer.writeAll("{\"type\":\"tool_use\",\"input\":{},\"id\":");
                try std.json.Stringify.value(call.call_id, .{}, writer);
                try writer.writeAll(",\"name\":");
                try std.json.Stringify.value(call.name, .{}, writer);
                try writer.writeAll("}}\n\n");
                try blockDeltaFrame(writer, index, "input_json_delta", "partial_json", call.arguments);
            },
        }
        try writer.print("data: {{\"type\":\"content_block_stop\",\"index\":{d}}}\n\n", .{index});
    }
    try writer.print("data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\",\"stop_sequence\":null}}}}\n\n", .{if (calls) "tool_use" else "end_turn"});
    try writer.writeAll("data: {\"type\":\"message_stop\"}\n\n");
}

fn bagText(bag: std.json.Value, name: []const u8) error{ForeignReasoning}![]const u8 {
    const member = bag.object.get(name) orelse return error.ForeignReasoning;
    return if (member == .string) member.string else error.ForeignReasoning;
}

fn blockDeltaFrame(writer: *std.Io.Writer, index: usize, kind: []const u8, member: []const u8, text: []const u8) std.Io.Writer.Error!void {
    try writer.print("data: {{\"type\":\"content_block_delta\",\"index\":{d},\"delta\":{{\"type\":\"{s}\",\"{s}\":", .{ index, kind, member });
    try std.json.Stringify.value(text, .{}, writer);
    try writer.writeAll("}}\n\n");
}
