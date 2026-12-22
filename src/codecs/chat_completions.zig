const std = @import("std");
const codec_abi = @import("../codec_abi.zig");
const json = @import("json.zig");
const responses = @import("responses.zig");
const import_transcript = @import("../import_transcript.zig");

const Range = codec_abi.Range;
const Reason = codec_abi.Reason;

pub const dialect: codec_abi.Dialect = .openai_chat_completions;

pub const manifest: codec_abi.Manifest = .{ .observe = .{ .request_id = "x-request-id" } };

pub const RequestHeader = enum(u8) { accept };

pub fn requestHeaders(settings: *const codec_abi.Settings, out: *codec_abi.Headers) void {
    _ = settings;
    out.clear();
    out.add(RequestHeader.accept, "text/event-stream");
}

pub const compacts = false;
pub const summarizes = true;
pub const text_before_calls = true;
pub const tool_result_images = false;

pub fn declaresTools() bool {
    return false;
}

pub const ClassifyScratch = responses.ClassifyScratch;
pub const classify = responses.classify;

pub fn effortChangeRefused(scratch: *const ClassifyScratch, status: u16, body: []const u8) bool {
    _ = .{ scratch, status, body };
    return false;
}

const no_calls_in_words = "{\"type\":\"text\",\"text\":\"" ++ codec_abi.summary_without_calls ++ "\"}";
const image_withheld = "{\"type\":\"text\",\"text\":\"[An image was returned here; this request format cannot send images in a tool result.]\"}";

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

const Open = enum(u8) { none, user, assistant_content, assistant_calls, tool };

pub const Carry = struct {
    messages: Messages = .unopened,
    open: Open = .none,
    part_comma: bool = false,
    tools_open: bool = false,
    effort: ?codec_abi.Effort = null,
    effort_seen: bool = false,
};

pub fn initial(starting_effort: ?codec_abi.Effort) Carry {
    _ = starting_effort;
    return .{};
}

pub const Encoder = struct {
    carry: Carry,
    item: enum(u8) { none, reasoning, message, call } = .none,

    pub fn encodeItem(self: *Encoder, header: *const codec_abi.ItemHeader, out: *codec_abi.Pieces) error{Declined}!void {
        out.len = 0;
        switch (header.item) {
            .settings => {
                out.literal("{\"model\":\"");
                out.content(0, .json_string_v1);
                out.literal("\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"prompt_cache_key\":\"rui\"");
            },
            .message => |author| {
                if (author == .instruction and self.carry.messages == .unopened) {
                    out.literal(",\"messages\":[{\"role\":\"system\",\"content\":\"");
                    out.content(0, .json_string_v1);
                    out.literal("\"}");
                    self.carry.messages = self.carry.messages.next(.message);
                    return;
                }
                self.part(.user, out);
                out.literal("{\"type\":\"text\",\"text\":\"");
                if (header.has(1)) {
                    out.content(1, .json_string_v1);
                    out.literal("\"},{\"type\":\"text\",\"text\":\"");
                }
                out.content(0, .json_string_v1);
                out.literal("\"}");
            },
            .output_open => |output| switch (output.kind) {
                .reasoning => self.item = .reasoning,
                .message => self.item = .message,
                .function_call => {
                    out.literal(switch (self.carry.open) {
                        .assistant_calls => ",{\"id\":\"",
                        .assistant_content => "],\"tool_calls\":[{\"id\":\"",
                        else => switch (self.separator()) {
                            inline else => |gap| comptime gap.text() ++ "{\"role\":\"assistant\",\"tool_calls\":[{\"id\":\"",
                        },
                    });
                    self.opened(.assistant_calls);
                    out.content(1, .json_string_v1);
                    out.literal("\",\"type\":\"function\",\"function\":{\"name\":\"");
                    out.content(0, .json_string_v1);
                    out.literal("\",\"arguments\":\"");
                    out.content(2, .json_string_v1);
                    out.literal("\"}}");
                    self.item = .call;
                },
                .compaction, .web_search_call, .reasoning_deadline, .current_time_reminder, .clock_call, .clock_call_output => return error.Declined,
            },
            .output_part => |output| switch (self.item) {
                .reasoning => {},
                .message => {
                    if (!header.has(0)) return error.Declined;
                    if (self.carry.open == .assistant_calls) return error.Declined;
                    self.part(.assistant_content, out);
                    switch (output.kind) {
                        .output_text => out.literal("{\"type\":\"text\",\"text\":\""),
                        .refusal => out.literal("{\"type\":\"refusal\",\"refusal\":\""),
                        else => return error.Declined,
                    }
                    out.content(0, .json_string_v1);
                    out.literal("\"}");
                },
                .call, .none => return error.Declined,
            },
            .output_close => {
                if (self.item == .none) return error.Declined;
                self.item = .none;
            },
            .tool_result => {
                self.open(.tool, out);
                out.literal("{\"role\":\"tool\",\"tool_call_id\":\"");
                out.content(0, .json_string_v1);
                out.literal("\",\"content\":\"");
                out.content(1, .json_string_v1);
                out.literal("\"}");
                self.carry.open = .none;
            },
            .image_message_open => if (self.carry.open != .user) self.open(.user, out),
            .image_message_close => {},
            .image_tool_open => {
                self.open(.tool, out);
                out.literal("{\"role\":\"tool\",\"tool_call_id\":\"");
                out.content(0, .json_string_v1);
                out.literal("\",\"content\":[");
                self.carry.part_comma = false;
            },
            .image_tool_close => {
                if (self.carry.open != .tool) return error.Declined;
                out.literal("]}");
                self.carry.open = .none;
            },
            .input_text => {
                self.partSeparator(out);
                out.literal("{\"type\":\"text\",\"text\":\"");
                out.content(0, .json_string_v1);
                out.literal("\"}");
            },
            .input_image => |mime| {
                self.partSeparator(out);
                if (self.carry.open == .tool) {
                    out.literal(image_withheld);
                    return;
                }
                out.literal(switch (mime) {
                    .png => "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,",
                    .jpeg => "{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/jpeg;base64,",
                });
                out.base64(0);
                out.literal("\"}}");
            },
            .operation => |effort| {
                self.carry.effort = effort;
                self.carry.effort_seen = true;
            },
            .effort_update => |effort| {
                self.carry.effort = effort;
                self.carry.effort_seen = true;
            },
            .required_read, .declare_open, .declared_tool, .declare_close, .compaction_trigger, .web_search => return error.Declined,
            .history_start => {
                if (self.carry.messages == .unopened) out.literal(",\"messages\":[");
                self.carry.messages = self.carry.messages.next(.history_start);
            },
            .history_end => {},
            .summary_request => {
                self.part(.user, out);
                out.literal("{\"type\":\"text\",\"text\":\"");
                out.content(0, .json_string_v1);
                out.literal("\"}," ++ no_calls_in_words);
            },
            .tools_start => {
                if (self.carry.messages == .unopened) return error.Declined;
                out.literal(if (self.carry.open != .none) "]}]" else "]");
                self.carry.open = .none;
                self.carry.tools_open = false;
            },
            .tool => {
                out.literal(if (self.carry.tools_open) "," else ",\"tools\":[");
                self.carry.tools_open = true;
                out.literal("{\"type\":\"function\",\"function\":{\"name\":\"");
                out.content(0, .json_string_v1);
                out.literal("\",\"description\":\"");
                out.content(1, .json_string_v1);
                out.literal("\",\"parameters\":");
                out.content(2, .verbatim);
                out.literal("}}");
            },
            .text_format => {
                if (!self.carry.effort_seen or self.carry.effort == .persistent) return error.Declined;
                if (self.carry.tools_open) {
                    out.literal("]");
                    self.carry.tools_open = false;
                }
                if (self.carry.effort) |effort| out.literal(effortField(effort));
                if (header.has(0)) {
                    out.literal(",\"response_format\":{\"type\":\"json_schema\",\"json_schema\":{\"name\":\"rui_output\",\"strict\":true,\"schema\":");
                    out.content(0, .verbatim);
                    out.literal("}}");
                }
            },
            .request_end => out.literal("}"),
        }
    }

    fn part(self: *Encoder, role: Open, out: *codec_abi.Pieces) void {
        if (self.carry.open != role) self.open(role, out);
        self.partSeparator(out);
    }

    fn open(self: *Encoder, role: Open, out: *codec_abi.Pieces) void {
        out.literal(switch (self.separator()) {
            inline else => |gap| switch (role) {
                inline .user, .assistant_content, .tool => |opening| comptime gap.text() ++ switch (opening) {
                    .user => "{\"role\":\"user\",\"content\":[",
                    .assistant_content => "{\"role\":\"assistant\",\"content\":[",
                    else => "",
                },
                .assistant_calls, .none => unreachable,
            },
        });
        self.opened(role);
    }

    fn separator(self: *const Encoder) Separator {
        if (self.carry.open != .none) return .close;
        return if (self.carry.messages == .comma) .comma else .first;
    }

    fn opened(self: *Encoder, role: Open) void {
        if (self.carry.open != role) self.carry.part_comma = false;
        self.carry.open = role;
        self.carry.messages = self.carry.messages.next(.message);
    }

    fn partSeparator(self: *Encoder, out: *codec_abi.Pieces) void {
        if (self.carry.part_comma) out.literal(",");
        self.carry.part_comma = true;
    }
};

const Separator = enum {
    first,
    comma,
    close,

    fn text(self: Separator) []const u8 {
        return switch (self) {
            .first => "",
            .comma => ",",
            .close => "]},",
        };
    }
};

fn effortField(effort: codec_abi.Effort) []const u8 {
    return switch (effort) {
        inline else => |value| comptime ",\"reasoning_effort\":\"" ++ @tagName(value) ++ "\"",
    };
}

const max_id_bytes = 128;
const max_completed_bytes = 1024;

fn Buffer(comptime capacity_bytes: usize) type {
    return struct {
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

const Building = enum(u8) { none, text, refusal, call };

const Finish = enum(u8) { none, stop, tool_calls, length, content_filter, other };

const Counts = struct { prompt: ?u64, cached: ?u64, completion: ?u64 };

const Named = struct { id: Range, name: Range };

const Call = struct {
    index: u64,
    identity: union(enum) { named: Named, refused: Reason },
    arguments: ?Range,
};

const ChunkStep = union(enum) { text: Range, refusal: Range, call: Call, indexed: codec_abi.Indexed, finish: Finish };

const Meta = struct { id: ?Range, model: ?Range, usage: ?Counts };

const StreamEvent = union(enum) {
    chunk: struct { meta: Meta, step: ?struct { what: ChunkStep, last: bool } },
    done,
    failed,
    invalid: Reason,
};

const Opening = union(enum) {
    text: Range,
    refusal: Range,
    call: struct { id: Range, name: Range, arguments: ?Range },

    fn building(self: Opening) Building {
        return switch (self) {
            .text => .text,
            .refusal => .refusal,
            .call => .call,
        };
    }

    fn body(self: Opening) ?Range {
        return switch (self) {
            .text, .refusal => |range| range,
            .call => |call| call.arguments,
        };
    }
};

const Ending = enum { quote, empty_arguments };

const Emit = union(enum) {
    nothing,
    open: Opening,
    indexed: codec_abi.Indexed,
    append: ?Range,
    close: Ending,
    complete,
    pass_error,
    invalid: Reason,

    fn whole(self: Emit) bool {
        return switch (self) {
            .nothing, .open, .append, .indexed => false,
            .close, .complete, .pass_error, .invalid => true,
        };
    }
};

const Move = struct {
    emit: Emit,
    after: Progress,
    again: bool = false,
    discard: bool = false,
    record: ?Meta = null,
};

const Progress = struct {
    phase: enum(u8) { streaming, finished, done } = .streaming,
    open: Building = .none,
    call_index: u64 = 0,
    next_call: u64 = 0,
    arguments: u64 = 0,
    step: u64 = 0,
    finish_reason: Finish = .none,

    fn next(self: Progress, event: StreamEvent) Move {
        const emit = self.decide(event);
        var after = self;
        var move: Move = .{ .emit = emit, .after = self };
        switch (emit) {
            .invalid, .pass_error => {
                move.discard = self.open != .none;
                after.open = .none;
                after.step = 0;
            },
            .complete => after.phase = .done,
            .close => {
                after.open = .none;
                move.again = true;
                move.record = event.chunk.meta;
            },
            .nothing, .open, .append, .indexed => {
                move.record = event.chunk.meta;
                const answered = event.chunk.step orelse return move;
                switch (emit) {
                    .open => |opening| after.open = opening.building(),
                    else => {},
                }
                switch (answered.what) {
                    .text, .refusal, .indexed => {},
                    .call => |entry| {
                        after.call_index = entry.index;
                        after.next_call = entry.index + 1;
                        after.arguments = (if (emit == .open) 0 else self.arguments) + if (entry.arguments) |range| range.length else 0;
                    },
                    .finish => |reason| {
                        after.finish_reason = reason;
                        after.phase = .finished;
                    },
                }
                after.step = if (answered.last) 0 else self.step + 1;
                move.again = !answered.last;
            },
        }
        move.after = after;
        return move;
    }

    fn decide(self: Progress, event: StreamEvent) Emit {
        if (self.phase == .done) return .{ .invalid = .late_provider_output };
        const parsed = switch (event) {
            .invalid => |reason| return .{ .invalid = reason },
            .failed => return .pass_error,
            .done => return if (self.phase == .finished) .complete else .{ .invalid = .incomplete_provider_output },
            .chunk => |parsed| parsed,
        };
        const answered = parsed.step orelse return .nothing;
        if (self.phase != .streaming) return .{ .invalid = .contradictory_provider_output };
        return switch (answered.what) {
            .text => |range| self.item(.{ .text = range }),
            .refusal => |range| self.item(.{ .refusal = range }),
            .call => |entry| self.call(entry),
            .indexed => |entry| if (self.open != .none) .{ .close = self.ending() } else .{ .indexed = entry },
            .finish => |reason| if (self.open == .none) .nothing else .{ .close = if (reason == .length) .quote else self.ending() },
        };
    }

    fn item(self: Progress, opening: Opening) Emit {
        if (self.open == opening.building()) return .{ .append = opening.body() };
        if (self.open != .none) return .{ .close = self.ending() };
        return .{ .open = opening };
    }

    fn call(self: Progress, entry: Call) Emit {
        if (self.open == .call and entry.index == self.call_index) return .{ .append = entry.arguments };
        if (entry.index < self.next_call) return .{ .invalid = .invalid_provider_index };
        if (self.open != .none) return .{ .close = self.ending() };
        return switch (entry.identity) {
            .refused => |reason| .{ .invalid = reason },
            .named => |named| self.item(.{ .call = .{ .id = named.id, .name = named.name, .arguments = entry.arguments } }),
        };
    }

    fn ending(self: Progress) Ending {
        return if (self.open == .call and self.arguments == 0) .empty_arguments else .quote;
    }
};

pub const Stream = struct {
    operation: codec_abi.Operation,
    progress: Progress = .{},
    id: Buffer(max_id_bytes) = .{},
    model: Buffer(codec_abi.max_model_bytes) = .{},
    usage: ?Counts = null,

    fn apply(self: *Stream, move: Move, data: []const u8) void {
        self.progress = move.after;
        const meta = move.record orelse return;
        if (meta.id) |range| self.id.set(rangeBytes(data, range));
        if (meta.model) |range| self.model.set(rangeBytes(data, range));
        if (meta.usage) |usage| self.usage = usage;
    }
};

pub fn begin(operation: codec_abi.Operation) Stream {
    return .{ .operation = operation };
}

pub fn finish(stream: *const Stream) ?Reason {
    if (stream.progress.phase == .done) return null;
    return if (stream.progress.open != .none) .provider_connection_closed else .incomplete_provider_output;
}

const element = "[]";

const Slot = enum {
    type,
    id,
    model,
    usage,
    prompt_tokens,
    completion_tokens,
    cached_tokens,
    @"error",
    reason,
    text,
    refusal,
    name,
    arguments,
    finish_reason,
    choice,
    choice_index,
    content,
    delta_refusal,
    choice_finish,
};

fn pathOf(slot: Slot) []const []const u8 {
    return switch (slot) {
        .prompt_tokens => &.{ "usage", "prompt_tokens" },
        .completion_tokens => &.{ "usage", "completion_tokens" },
        .cached_tokens => &.{ "usage", "prompt_tokens_details", "cached_tokens" },
        .choice => &.{ "choices", element },
        .choice_index => &.{ "choices", element, "index" },
        .content => &.{ "choices", element, "delta", "content" },
        .delta_refusal => &.{ "choices", element, "delta", "refusal" },
        .choice_finish => &.{ "choices", element, "finish_reason" },
        inline else => |top| &.{@tagName(top)},
    };
}

const CallSlot = enum { index, id, type, function, name, arguments };

const call_entry = [_][]const u8{ "choices", element, "delta", "tool_calls", element };

fn callPathOf(slot: CallSlot) []const []const u8 {
    return switch (slot) {
        .index => &.{"index"},
        .type => &.{"type"},
        .function => &.{"function"},
        .id => &.{"id"},
        .name => &.{ "function", "name" },
        .arguments => &.{ "function", "arguments" },
    };
}

const max_path = call_entry.len + 2;
const max_key_bytes = 32;
const window = 3;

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

    fn once(self: *const Member) anyerror!?*const Member {
        return switch (self.count) {
            0 => null,
            1 => self,
            else => reasonError(.duplicate_json_field),
        };
    }

    fn string(self: *const Member) anyerror!Range {
        const member = (try self.once()) orelse return reasonError(.missing_provider_field);
        if (member.kind != .string) return reasonError(.expected_json_string);
        return member.range;
    }

    fn optionalString(self: *const Member) anyerror!?Range {
        const member = (try self.once()) orelse return null;
        if (member.kind == .literal and member.literal == .null_value) return null;
        if (member.kind != .string) return reasonError(.expected_json_string);
        return member.range;
    }

    fn nonEmpty(self: *const Member) anyerror!?Range {
        const range = (try self.optionalString()) orelse return null;
        return if (range.length == 0) null else range;
    }

    fn optionalCount(self: *const Member) anyerror!?u64 {
        const member = (try self.once()) orelse return null;
        return member.plainCount();
    }
};

const Scan = struct {
    const unmatched: u8 = 0xff;

    keys: [max_path + 1][max_key_bytes]u8 = undefined,
    key_len: [max_path + 1]u8 = @splat(unmatched),
    current: [max_path + 1]?*Member = @splat(null),
    values: std.enums.EnumArray(Slot, Member) = .initFill(.{}),
    calls: [window]std.enums.EnumArray(CallSlot, Member) = @splat(.initFill(.{})),
    first_call: u64 = 0,
    entries: u64 = 0,
    entry: ?usize = null,

    fn value(self: *const Scan, slot: Slot) *const Member {
        return self.values.getPtrConst(slot);
    }

    fn call(self: *const Scan, ordinal: u64, slot: CallSlot) *const Member {
        return self.calls[@intCast(ordinal - self.first_call)].getPtrConst(slot);
    }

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
        const member = self.memberAt(reader, depth) orelse {
            self.current[depth] = null;
            return;
        };
        self.current[depth] = member;
        member.count +|= 1;
        member.kind = kind;
        member.start = reader.offset;
        member.literal = null;
    }

    pub fn end(self: *Scan, reader: *const json.Reader, kind: json.Kind, depth: u8) void {
        if (depth == 0 or depth > max_path) return;
        const member = self.current[depth] orelse return;
        self.current[depth] = null;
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

    fn memberAt(self: *Scan, reader: *const json.Reader, depth: u8) ?*Member {
        inline for (@typeInfo(Slot).@"enum".field_names) |name| {
            const slot: Slot = @field(Slot, name);
            const path = comptime pathOf(slot);
            if (path.len == depth and self.matches(reader, path, 1)) return self.values.getPtr(slot);
        }
        if (depth < call_entry.len or !self.matches(reader, &call_entry, 1)) return null;
        if (depth == call_entry.len) {
            const ordinal = self.entries;
            self.entries += 1;
            self.entry = if (ordinal >= self.first_call and ordinal - self.first_call < window) @intCast(ordinal - self.first_call) else null;
            return null;
        }
        const at = self.entry orelse return null;
        inline for (@typeInfo(CallSlot).@"enum".field_names) |name| {
            const slot: CallSlot = @field(CallSlot, name);
            const path = comptime callPathOf(slot);
            if (call_entry.len + path.len == depth and self.matches(reader, path, call_entry.len + 1)) return self.calls[at].getPtr(slot);
        }
        return null;
    }

    fn matches(self: *const Scan, reader: *const json.Reader, path: []const []const u8, from: usize) bool {
        for (path, from..) |name, depth| {
            if (std.mem.eql(u8, name, element)) {
                if (!reader.inArray(@intCast(depth))) return false;
                continue;
            }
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

fn rangeBytes(data: []const u8, range: Range) []const u8 {
    return data[@intCast(range.start)..][0..@intCast(range.length)];
}

fn invalidText(reason: Reason) []const u8 {
    @setEvalBranchQuota(100_000);
    return switch (reason) {
        inline else => |known| std.fmt.comptimePrint("{{\"type\":\"rui.invalid\",\"reason\":\"{s}\"}}", .{@tagName(known)}),
    };
}

const Steps = struct {
    content: ?Range,
    refusal: ?Range,
    calls: u64,
    finish: ?Finish,

    fn of(scan: *const Scan) anyerror!Steps {
        return .{
            .content = try scan.value(.content).nonEmpty(),
            .refusal = try scan.value(.delta_refusal).nonEmpty(),
            .calls = scan.entries,
            .finish = try finishOf(scan.value(.choice_finish)),
        };
    }

    fn total(self: Steps) u64 {
        return @as(u64, @intFromBool(self.content != null)) + @intFromBool(self.refusal != null) + self.calls + @intFromBool(self.finish != null);
    }

    fn at(self: Steps, scan: *const Scan, ordinal: u64, indices: ?[]const u64) anyerror!ChunkStep {
        var rest = ordinal;
        if (self.content) |range| {
            if (rest == 0) return .{ .text = range };
            rest -= 1;
        }
        if (self.refusal) |range| {
            if (rest == 0) return .{ .refusal = range };
            rest -= 1;
        }
        if (rest < self.calls) return callAt(scan, rest, indices);
        return .{ .finish = self.finish.? };
    }
};

fn callAt(scan: *const Scan, ordinal: u64, indices: ?[]const u64) anyerror!ChunkStep {
    const index_member = (try scan.call(ordinal, .index).once()) orelse return reasonError(.missing_provider_field);
    const index = index_member.plainCount() orelse return reasonError(.invalid_provider_index);
    const arguments = try scan.call(ordinal, .arguments).nonEmpty();
    if (indices) |selected| {
        const kind = scan.call(ordinal, .type);
        if (try kind.optionalString() != null and !std.mem.eql(u8, kind.decoded() orelse "", "function")) return reasonError(.unsupported_provider_output);
        if (try scan.call(ordinal, .function).once()) |function| if (function.kind != .object) return reasonError(.malformed_provider_output);
        if (selected.len == 0 or std.mem.indexOfScalar(u64, selected, index) != null) return .{ .indexed = .{
            .index = index,
            .id = try scan.call(ordinal, .id).optionalString(),
            .name = try scan.call(ordinal, .name).optionalString(),
            .arguments = arguments,
            .ending = endingText(.quote),
            .empty_ending = endingText(.empty_arguments),
        } };
    }
    const named = namedAt(scan, ordinal) catch |err| return .{ .call = .{ .index = index, .identity = .{ .refused = reasonOf(err) }, .arguments = arguments } };
    return .{ .call = .{ .index = index, .identity = .{ .named = named }, .arguments = arguments } };
}

fn namedAt(scan: *const Scan, ordinal: u64) anyerror!Named {
    const id = try scan.call(ordinal, .id).string();
    const name = try scan.call(ordinal, .name).string();
    if (id.length == 0 or name.length == 0) return reasonError(.empty_provider_identity);
    return .{ .id = id, .name = name };
}

fn finishOf(member: *const Member) anyerror!?Finish {
    _ = (try member.nonEmpty()) orelse return null;
    const word = member.decoded() orelse return .other;
    const known = std.meta.stringToEnum(Finish, word) orelse return .other;
    return if (known == .none) .other else known;
}

pub fn normalize(stream: *Stream, scratch: *InterpretScratch, data: []const u8, out: *codec_abi.Normalized) void {
    normalizeIndexed(stream, scratch, data, out, null);
}

pub fn normalizeIndexed(stream: *Stream, scratch: *InterpretScratch, data: []const u8, out: *codec_abi.Normalized, indices: ?[]const u64) void {
    const event = eventOf(stream.progress.step, scratch, data, indices) catch |err| StreamEvent{ .invalid = reasonOf(err) };
    const move = stream.progress.next(event);
    stream.apply(move, data);
    render(move, stream, &scratch.tail, data, out);
}

fn eventOf(ordinal: u64, scratch: *InterpretScratch, data: []const u8, indices: ?[]const u64) anyerror!StreamEvent {
    if (std.mem.eql(u8, data, "[DONE]")) return .done;
    scratch.scan = .{ .first_call = ordinal -| (window - 1) };
    try scratch.reader.read(data, &scratch.scan);
    const scan = &scratch.scan;
    if (scan.value(.@"error").count != 0) return .failed;
    const meta = try metaOf(scan);
    const steps = try Steps.of(scan);
    const total = steps.total();
    if (total == 0) return .{ .chunk = .{ .meta = meta, .step = null } };
    return .{ .chunk = .{ .meta = meta, .step = .{ .what = try steps.at(scan, ordinal, indices), .last = ordinal + 1 == total } } };
}

fn metaOf(scan: *const Scan) anyerror!Meta {
    const id = try scan.value(.id).optionalString();
    if (id) |range| if (range.length > max_id_bytes) return reasonError(.provider_value_too_long);
    const model = try scan.value(.model).optionalString();
    if (model) |range| if (range.length > codec_abi.max_model_bytes) return reasonError(.provider_value_too_long);
    if (scan.value(.choice).count > 1) return reasonError(.invalid_provider_index);
    if (try scan.value(.choice_index).once()) |index| if (index.plainCount() != 0) return reasonError(.invalid_provider_index);
    const meta: Meta = .{ .id = id, .model = model, .usage = null };
    const usage = (try scan.value(.usage).once()) orelse return meta;
    return switch (usage.kind) {
        .object => .{ .id = id, .model = model, .usage = .{
            .prompt = try scan.value(.prompt_tokens).optionalCount(),
            .cached = try scan.value(.cached_tokens).optionalCount(),
            .completion = try scan.value(.completion_tokens).optionalCount(),
        } },
        .literal => if (usage.literal == .null_value) meta else reasonError(.unexpected_json_delimiter),
        else => reasonError(.unexpected_json_delimiter),
    };
}

fn render(move: Move, stream: *const Stream, tail: *[max_completed_bytes]u8, data: []const u8, out: *codec_abi.Normalized) void {
    out.* = .{ .invalid = move.emit == .invalid, .whole = move.emit.whole(), .discard = move.discard, .again = move.again };
    switch (move.emit) {
        .nothing => {},
        .open => |opening| switch (opening) {
            .text => |range| {
                out.literal("{\"type\":\"text\",\"text\":\"");
                out.copy(range);
            },
            .refusal => |range| {
                out.literal("{\"type\":\"refusal\",\"refusal\":\"");
                out.copy(range);
            },
            .call => |call| {
                callHeader(out, call.id, call.name);
                if (call.arguments) |range| out.copy(range);
            },
        },
        .append => |range| if (range) |bytes| out.copy(bytes),
        .indexed => |entry| {
            out.indexed = entry;
            if (entry.id != null and entry.name != null) callHeader(out, entry.id.?, entry.name.?);
        },
        .close => |ending| out.literal(endingText(ending)),
        .complete => {
            var writer: std.Io.Writer = .fixed(tail);
            writeCompleted(stream, &writer) catch unreachable;
            out.literal(writer.buffered());
        },
        .pass_error => out.copy(.{ .start = 0, .length = data.len }),
        .invalid => |reason| out.literal(invalidText(reason)),
    }
}

fn callHeader(out: *codec_abi.Normalized, id: Range, name: Range) void {
    out.literal("{\"type\":\"function_call\",\"id\":\"");
    out.copy(id);
    out.literal("\",\"name\":\"");
    out.copy(name);
    out.literal("\",\"arguments\":\"");
}

fn endingText(ending: Ending) []const u8 {
    return switch (ending) {
        .quote => "\"}",
        .empty_arguments => "{}\"}",
    };
}

fn writeCompleted(stream: *const Stream, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("{\"type\":\"rui.completed\",\"id\":\"");
    try writer.writeAll(stream.id.slice());
    try writer.writeAll("\",\"model\":\"");
    try writer.writeAll(stream.model.slice());
    try writer.print("\",\"finish_reason\":\"{t}\",\"usage\":", .{stream.progress.finish_reason});
    const usage = stream.usage orelse return writer.writeAll("null}");
    try writer.writeAll("{\"prompt_tokens\":");
    try writeCount(writer, usage.prompt);
    try writer.writeAll(",\"completion_tokens\":");
    try writeCount(writer, usage.completion);
    try writer.writeAll(",\"prompt_tokens_details\":{\"cached_tokens\":");
    try writeCount(writer, usage.cached);
    try writer.writeAll("}}}");
}

fn writeCount(writer: *std.Io.Writer, count: ?u64) std.Io.Writer.Error!void {
    if (count) |value| try writer.print("{d}", .{value}) else try writer.writeAll("null");
}

pub const InterpretScratch = struct {
    reader: json.Reader = undefined,
    scan: Scan = .{},
    tail: [max_completed_bytes]u8 = undefined,
    failure: ClassifyScratch = undefined,
};

const Verdict = @FieldType(codec_abi.Event, "what");

const Document = enum { text, refusal, function_call };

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
    if (scan.value(.type).count == 0 and scan.value(.@"error").count != 0) return streamError(scratch, data);
    _ = try scan.value(.type).string();
    const type_text = scan.value(.type).decoded() orelse return reasonError(.unsupported_event_type);
    if (std.mem.eql(u8, type_text, "rui.completed")) return completed(scan, at);
    if (std.mem.eql(u8, type_text, "rui.invalid")) {
        const tag = scan.value(.reason).decoded() orelse return reasonError(.malformed_provider_output);
        return reasonError(std.meta.stringToEnum(Reason, tag) orelse return reasonError(.malformed_provider_output));
    }
    const document = std.meta.stringToEnum(Document, type_text) orelse return reasonError(.unsupported_event_type);
    at.stage = .item;
    return switch (document) {
        .text, .refusal => itemVerdict(data, .message, @splat(zero_range)),
        .function_call => blk: {
            if (operation == .compaction) return reasonError(.unsupported_provider_output);
            const name = try scan.value(.name).string();
            const id = try scan.value(.id).string();
            const arguments = try scan.value(.arguments).string();
            break :blk itemVerdict(data, .function_call, .{ name, id, arguments });
        },
    };
}

const zero_range: Range = .{ .start = 0, .length = 0 };

fn itemVerdict(data: []const u8, kind: codec_abi.OutputKind, call: [3]Range) Verdict {
    return .{ .item = .{
        .kind = kind,
        .phase = .unphased,
        .answer_phase = .unphased,
        .omit_reasoning_text = false,
        .whole = .{ .start = 0, .length = data.len },
        .id = null,
        .call = call,
        .members = .{ .offset = 0, .scope = .item, .kind = kind, .phase = .unphased, .array = .none, .text = zero_range },
    } };
}

fn streamError(scratch: *InterpretScratch, data: []const u8) Verdict {
    var body: codec_abi.ErrorBody = undefined;
    classify(&scratch.failure, data, &body);
    return .{ .failed = .{
        .reason = if (body.context_overflow) .context_overflow else .reported_provider_failure,
        .refusal = body.refusal,
        .report = .{ .code = body.report.code, .message = body.report.message },
    } };
}

fn completed(scan: *const Scan, at: *codec_abi.At) anyerror!Verdict {
    at.* = .{ .stage = .response, .output_index = null };
    const finish_range = try scan.value(.finish_reason).string();
    const word = scan.value(.finish_reason).decoded() orelse "";
    if (std.mem.eql(u8, word, "content_filter")) return .{ .failed = .{
        .reason = .reported_provider_failure,
        .refusal = .policy,
        .report = .{ .code = .{ .escape = .json_string_v1, .start = finish_range.start, .length = finish_range.length }, .message = null },
    } };
    const ending: codec_abi.Ending = if (std.mem.eql(u8, word, "length")) .length_limit else .whole;
    if (ending == .whole and !std.mem.eql(u8, word, "stop") and !std.mem.eql(u8, word, "tool_calls")) return failure(.unsupported_response_status);
    const id = try scan.value(.id).string();
    if (id.length == 0) return reasonError(.empty_provider_identity);
    const model = try scan.value(.model).string();
    const usage = (try scan.value(.usage).once()) orelse return reasonError(.missing_provider_field);
    return .{ .completed = .{
        .ending = ending,
        .check = null,
        .response_id = id,
        .served_model = if (model.length == 0) null else model,
        .output = .{ .offset = 0, .scope = .output, .kind = .message, .phase = .unphased, .array = .none, .text = zero_range },
        .usage = switch (usage.kind) {
            .object => .{ .report = .{ .whole = usage.range, .counts = usageCounts(scan) } },
            .literal => if (usage.literal == .null_value) .absent else return reasonError(.unexpected_json_delimiter),
            else => return reasonError(.unexpected_json_delimiter),
        },
    } };
}

fn failure(reason: Reason) Verdict {
    return .{ .failed = .{ .reason = reason, .refusal = null, .report = .{ .code = null, .message = null } } };
}

fn usageCounts(scan: *const Scan) ?codec_abi.Usage {
    const prompt = scan.value(.prompt_tokens).plainCount() orelse return null;
    const output = scan.value(.completion_tokens).plainCount() orelse return null;
    const cached = scan.value(.cached_tokens).plainCount() orelse 0;
    if (cached > prompt) return null;
    return .{ .uncached = prompt - cached, .cache_read = cached, .cache_write = 0, .output = output };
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
    const kind = documentType(document) orelse return null;
    while (nextKey(document, cursor.offset)) |found| {
        cursor.offset = found.end;
        const name = rangeBytes(document, found.key);
        if (std.mem.eql(u8, name, "type")) continue;
        switch (kind) {
            .text => if (std.mem.eql(u8, name, "text")) return partOf(cursor, document, found, .output_text),
            .refusal => if (std.mem.eql(u8, name, "refusal")) return partOf(cursor, document, found, .refusal),
            .function_call => if (std.mem.eql(u8, name, "id") or std.mem.eql(u8, name, "name") or std.mem.eql(u8, name, "arguments")) continue,
        }
        return .{ .bag = .{ .start = found.start, .length = found.end - found.start } };
    }
    return null;
}

fn partOf(cursor: *codec_abi.Cursor, document: []const u8, found: Found, kind: codec_abi.PartKind) codec_abi.Member {
    cursor.scope = .part;
    return .{ .part = .{ .array = .content, .kind = kind, .text = json.stringAt(document, @intCast(found.value)).contents } };
}

fn documentType(document: []const u8) ?Document {
    var offset: u64 = 0;
    while (nextKey(document, offset)) |found| {
        offset = found.end;
        if (!std.mem.eql(u8, rangeBytes(document, found.key), "type")) continue;
        const value = json.stringAt(document, @intCast(found.value)).contents;
        return std.meta.stringToEnum(Document, rangeBytes(document, value));
    }
    return null;
}

const Found = struct { start: u64, key: Range, value: u64, end: u64 };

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

pub fn nextHostedTarget(document: []const u8, call: *const codec_abi.HostedCall, cursor: *codec_abi.HostedCursor) ?Range {
    _ = .{ document, call, cursor };
    unreachable;
}

pub fn frameImport(arena: std.mem.Allocator, writer: *std.Io.Writer, model: []const u8, replies: []const import_transcript.Reply) codec_abi.FrameError!void {
    _ = arena;
    var calls: u64 = 0;
    for (replies) |reply| {
        try chunkOpen(writer, model);
        switch (reply) {
            .text => |text| {
                try writer.writeAll("{\"content\":");
                try std.json.Stringify.value(text, .{}, writer);
                try writer.writeAll("}");
            },
            .reasoning => return error.ForeignReasoning,
            .call => |call| {
                try writer.print("{{\"tool_calls\":[{{\"index\":{d},\"id\":", .{calls});
                try std.json.Stringify.value(call.call_id, .{}, writer);
                try writer.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
                try std.json.Stringify.value(call.name, .{}, writer);
                try writer.writeAll(",\"arguments\":");
                try std.json.Stringify.value(call.arguments, .{}, writer);
                try writer.writeAll("}}]}");
                calls += 1;
            },
        }
        try writer.writeAll(",\"finish_reason\":null}]}\n\n");
    }
    try chunkOpen(writer, model);
    try writer.print("{{}},\"finish_reason\":\"{s}\"}}]}}\n\ndata: [DONE]\n\n", .{if (calls != 0) "tool_calls" else "stop"});
}

fn chunkOpen(writer: *std.Io.Writer, model: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll("data: {\"id\":\"imported\",\"object\":\"chat.completion.chunk\",\"model\":");
    try std.json.Stringify.value(model, .{}, writer);
    try writer.writeAll(",\"choices\":[{\"index\":0,\"delta\":");
}

const Step = struct {
    header: codec_abi.ItemHeader,
    strings: [codec_abi.max_handles][]const u8,
};

const no_strings: [codec_abi.max_handles][]const u8 = .{ "", "", "" };

fn step(value: codec_abi.Item, handles: u8, strings: [codec_abi.max_handles][]const u8) Step {
    return .{ .header = .{ .item = value, .handles = handles }, .strings = strings };
}

fn settingsItem() codec_abi.Item {
    return .{ .settings = .{ .effort = null, .session_affinity = @splat(0), .output_limit = 0, .model_length = 0 } };
}

fn openedOutput(kind: codec_abi.OutputKind) codec_abi.Item {
    return .{ .output_open = .{ .kind = kind, .phase = .unphased, .omit_reasoning_text = false } };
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
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.buffered(), .{});
    parsed.deinit();
}

const request_steps = [_]Step{
    step(settingsItem(), 0b1, .{ "m1", "", "" }),
    step(.{ .message = .instruction }, 0b1, .{ "be brief", "", "" }),
    step(.history_start, 0, no_strings),
    step(.{ .message = .user }, 0b1, .{ "hi", "", "" }),
    step(openedOutput(.reasoning), 0, no_strings),
    step(.{ .output_part = .{ .array = .content, .kind = .reasoning_text } }, 0b1, .{ "think", "", "" }),
    step(.output_close, 0b1, .{ "\"encrypted_content\":\"x\"", "", "" }),
    step(openedOutput(.message), 0, no_strings),
    step(.{ .output_part = .{ .array = .content, .kind = .output_text } }, 0b1, .{ "looking", "", "" }),
    step(.output_close, 0, no_strings),
    step(openedOutput(.function_call), 0b111, .{ "lookup", "call_1", "{\\\"q\\\":1}" }),
    step(.output_close, 0, no_strings),
    step(openedOutput(.function_call), 0b111, .{ "lookup", "call_2", "{}" }),
    step(.output_close, 0, no_strings),
    step(.tool_result, 0b11, .{ "call_1", "42", "" }),
    step(.tool_result, 0b11, .{ "call_2", "7", "" }),
    step(openedOutput(.message), 0, no_strings),
    step(.{ .output_part = .{ .array = .content, .kind = .output_text } }, 0b1, .{ "done", "", "" }),
    step(.output_close, 0, no_strings),
    step(.{ .message = .instruction }, 0b1, .{ "now terse", "", "" }),
    step(.history_end, 0, no_strings),
    step(.{ .operation = .high }, 0, no_strings),
    step(.tools_start, 0, no_strings),
    step(.tool, 0b111, .{ "lookup", "Look up", "{\"type\":\"object\"}" }),
    step(.text_format, 0b1, .{ "{\"type\":\"object\"}", "", "" }),
    step(.request_end, 0, no_strings),
};

test "CC-1 a whole request encodes to its exact Chat Completions body" {
    try expectEncoding(&request_steps, "{\"model\":\"m1\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"prompt_cache_key\":\"rui\"," ++
        "\"messages\":[{\"role\":\"system\",\"content\":\"be brief\"}," ++
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}," ++
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"looking\"}]," ++
        "\"tool_calls\":[{\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{\\\"q\\\":1}\"}}," ++
        "{\"id\":\"call_2\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{}\"}}]}," ++
        "{\"role\":\"tool\",\"tool_call_id\":\"call_1\",\"content\":\"42\"}," ++
        "{\"role\":\"tool\",\"tool_call_id\":\"call_2\",\"content\":\"7\"}," ++
        "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"done\"}]}," ++
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"now terse\"}]}]," ++
        "\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"description\":\"Look up\",\"parameters\":{\"type\":\"object\"}}}]," ++
        "\"reasoning_effort\":\"high\",\"response_format\":{\"type\":\"json_schema\",\"json_schema\":{\"name\":\"rui_output\",\"strict\":true,\"schema\":{\"type\":\"object\"}}}}");
}

test "CC-2 resuming at an item boundary writes what an uninterrupted encoding writes" {
    var full_buffer: [4096]u8 = undefined;
    var full: std.Io.Writer = .fixed(&full_buffer);
    var whole: Encoder = .{ .carry = initial(null) };
    try encodeSteps(&whole, &request_steps, &full);
    var checked: usize = 0;
    for (0..request_steps.len + 1) |cut| {
        var first_buffer: [4096]u8 = undefined;
        var first_out: std.Io.Writer = .fixed(&first_buffer);
        var first: Encoder = .{ .carry = initial(null) };
        try encodeSteps(&first, request_steps[0..cut], &first_out);
        if (first.item != .none) continue;
        checked += 1;
        var second: Encoder = .{ .carry = first.carry };
        var rest_buffer: [4096]u8 = undefined;
        var rest: std.Io.Writer = .fixed(&rest_buffer);
        try encodeSteps(&second, request_steps[cut..], &rest);
        var joined: [8192]u8 = undefined;
        try std.testing.expectEqualStrings(full.buffered(), try std.fmt.bufPrint(&joined, "{s}{s}", .{ first_out.buffered(), rest.buffered() }));
    }
    try std.testing.expect(checked > 8);
}

test "CC-3 images go to user messages as data URLs, and an image in a tool result is named in text" {
    try expectEncoding(&.{
        step(settingsItem(), 0b1, .{ "m", "", "" }),
        step(.history_start, 0, no_strings),
        step(.{ .image_message_open = .user }, 0, no_strings),
        step(.input_text, 0b1, .{ "look", "", "" }),
        step(.{ .input_image = .png }, 0b1, .{ "ab", "", "" }),
        step(.image_message_close, 0, no_strings),
        step(openedOutput(.function_call), 0b111, .{ "read_image", "c", "{}" }),
        step(.output_close, 0, no_strings),
        step(.image_tool_open, 0b1, .{ "c", "", "" }),
        step(.input_text, 0b1, .{ "an image", "", "" }),
        step(.{ .input_image = .jpeg }, 0b1, .{ "ab", "", "" }),
        step(.image_tool_close, 0, no_strings),
        step(.tools_start, 0, no_strings),
        step(.request_end, 0, no_strings),
    }, "{\"model\":\"m\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"prompt_cache_key\":\"rui\",\"messages\":[" ++
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"look\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,YWI=\"}}]}," ++
        "{\"role\":\"assistant\",\"tool_calls\":[{\"id\":\"c\",\"type\":\"function\",\"function\":{\"name\":\"read_image\",\"arguments\":\"{}\"}}]}," ++
        "{\"role\":\"tool\",\"tool_call_id\":\"c\",\"content\":[{\"type\":\"text\",\"text\":\"an image\"}," ++ image_withheld ++ "]}]}");
}

test "CC-4 a summary request asks in words for text and keeps the request otherwise unchanged" {
    try expectEncoding(&.{
        step(settingsItem(), 0b1, .{ "m", "", "" }),
        step(.history_start, 0, no_strings),
        step(.{ .message = .user }, 0b1, .{ "hi", "", "" }),
        step(.summary_request, 0b1, .{ "keep it", "", "" }),
        step(.tools_start, 0, no_strings),
        step(.request_end, 0, no_strings),
    }, "{\"model\":\"m\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"prompt_cache_key\":\"rui\",\"messages\":[" ++
        "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"hi\"},{\"type\":\"text\",\"text\":\"keep it\"}," ++ no_calls_in_words ++ "]}]}");
}

test "CC-5 the widest items fit the piece budget, and what the wire cannot take is declined" {
    var encoder: Encoder = .{ .carry = initial(null) };
    var pieces: codec_abi.Pieces = .{ .len = 0 };
    try encoder.encodeItem(&.{ .item = settingsItem(), .handles = 0b1 }, &pieces);
    try encoder.encodeItem(&.{ .item = .history_start, .handles = 0 }, &pieces);
    try encoder.encodeItem(&.{ .item = .{ .message = .user }, .handles = 0b11 }, &pieces);
    try std.testing.expect(pieces.len <= codec_abi.max_pieces);
    try encoder.encodeItem(&.{ .item = openedOutput(.function_call), .handles = 0b111 }, &pieces);
    try std.testing.expect(pieces.len <= codec_abi.max_pieces);
    try encoder.encodeItem(&.{ .item = .output_close, .handles = 0 }, &pieces);
    try encoder.encodeItem(&.{ .item = openedOutput(.message), .handles = 0 }, &pieces);
    try std.testing.expectError(error.Declined, encoder.encodeItem(&.{ .item = .{ .output_part = .{ .array = .content, .kind = .output_text } }, .handles = 0b1 }, &pieces));
    for ([_]codec_abi.Item{ .compaction_trigger, .web_search, .declare_open, openedOutput(.compaction), openedOutput(.web_search_call), openedOutput(.reasoning_deadline), openedOutput(.current_time_reminder), openedOutput(.clock_call), openedOutput(.clock_call_output) }) |item| {
        try std.testing.expectError(error.Declined, encoder.encodeItem(&.{ .item = item, .handles = 0 }, &pieces));
    }
    for ([_]codec_abi.Item{ .{ .operation = .persistent }, .{ .effort_update = .persistent } }) |effort| {
        var persistent: Encoder = .{ .carry = initial(null) };
        try persistent.encodeItem(&.{ .item = effort, .handles = 0 }, &pieces);
        try std.testing.expectError(error.Declined, persistent.encodeItem(&.{ .item = .text_format, .handles = 0 }, &pieces));
    }
}

fn chunk(comptime delta: []const u8, comptime finish_reason: []const u8) []const u8 {
    return "{\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":" ++ delta ++ ",\"logprobs\":null,\"finish_reason\":" ++ finish_reason ++ "}],\"usage\":null}";
}

fn callDelta(comptime entries: []const u8) []const u8 {
    return "{\"tool_calls\":[" ++ entries ++ "]}";
}

const usage_chunk = "{\"id\":\"chatcmpl-1\",\"object\":\"chat.completion.chunk\",\"model\":\"m\",\"choices\":[],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":5,\"total_tokens\":17,\"prompt_tokens_details\":{\"cached_tokens\":4}}}";
const stop_chunk = chunk("{}", "\"stop\"");
const role_chunk = chunk("{\"role\":\"assistant\",\"content\":\"\",\"refusal\":null}", "null");
const done_marker = "[DONE]";

fn completedText(comptime finish_reason: []const u8, comptime usage: []const u8) []const u8 {
    return "{\"type\":\"rui.completed\",\"id\":\"chatcmpl-1\",\"model\":\"m\",\"finish_reason\":\"" ++ finish_reason ++ "\",\"usage\":" ++ usage ++ "}";
}

const reported_usage = "{\"prompt_tokens\":12,\"completion_tokens\":5,\"prompt_tokens_details\":{\"cached_tokens\":4}}";

const Assembled = struct {
    documents: [8][512]u8 = undefined,
    lengths: [8]usize = @splat(0),
    count: usize = 0,
    pending: [512]u8 = undefined,
    pending_len: usize = 0,
    passes: usize = 0,
    fragment_bytes: usize = 0,

    fn feed(self: *Assembled, stream: *Stream, scratch: *InterpretScratch, data: []const u8) void {
        while (true) {
            var out: codec_abi.Normalized = .{};
            normalize(stream, scratch, data, &out);
            self.passes += 1;
            if (out.discard) self.pending_len = 0;
            for (out.slice()) |fragment| {
                const bytes = switch (fragment) {
                    .literal => |literal| literal,
                    .copy => |range| rangeBytes(data, range),
                };
                @memcpy(self.pending[self.pending_len..][0..bytes.len], bytes);
                self.pending_len += bytes.len;
                self.fragment_bytes += bytes.len;
            }
            if (out.whole) {
                @memcpy(self.documents[self.count][0..self.pending_len], self.pending[0..self.pending_len]);
                self.lengths[self.count] = self.pending_len;
                self.count += 1;
                self.pending_len = 0;
            }
            if (!out.again) return;
        }
    }

    fn document(self: *const Assembled, at: usize) []const u8 {
        return self.documents[at][0..self.lengths[at]];
    }
};

fn invalid(comptime reason: Reason) []const u8 {
    return comptime invalidText(reason);
}

test "CC-6 each chunk's steps close and open whole documents, one step per pass, in the stream's order" {
    const call_open = "{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"\"}}";
    const Row = struct { name: []const u8, chunks: []const []const u8, documents: []const []const u8, finish: ?Reason = null };
    const rows = [_]Row{
        .{
            .name = "text over two chunks, then usage",
            .chunks = &.{ role_chunk, chunk("{\"content\":\"Hel\"}", "null"), chunk("{\"content\":\"lo\"}", "null"), stop_chunk, usage_chunk, done_marker },
            .documents = &.{ "{\"type\":\"text\",\"text\":\"Hello\"}", completedText("stop", reported_usage) },
        },
        .{
            .name = "refusal",
            .chunks = &.{ chunk("{\"refusal\":\"I can't\"}", "null"), stop_chunk, done_marker },
            .documents = &.{ "{\"type\":\"refusal\",\"refusal\":\"I can't\"}", completedText("stop", "null") },
        },
        .{
            .name = "one call over many chunks",
            .chunks = &.{
                chunk(callDelta(call_open), "null"),
                chunk(callDelta("{\"index\":0,\"function\":{\"arguments\":\"{\\\"q\\\"\"}}"), "null"),
                chunk(callDelta("{\"index\":0,\"function\":{\"arguments\":\":1}\"}}"), "null"),
                chunk("{}", "\"tool_calls\""),
                done_marker,
            },
            .documents = &.{ "{\"type\":\"function_call\",\"id\":\"call_1\",\"name\":\"lookup\",\"arguments\":\"{\\\"q\\\":1}\"}", completedText("tool_calls", "null") },
        },
        .{
            .name = "two calls and the finish in one chunk",
            .chunks = &.{
                chunk(callDelta("{\"index\":0,\"id\":\"a\",\"type\":\"function\",\"function\":{\"name\":\"f\",\"arguments\":\"{}\"}}," ++
                    "{\"index\":1,\"id\":\"b\",\"type\":\"function\",\"function\":{\"name\":\"g\"}}"), "\"tool_calls\""),
                done_marker,
            },
            .documents = &.{
                "{\"type\":\"function_call\",\"id\":\"a\",\"name\":\"f\",\"arguments\":\"{}\"}",
                "{\"type\":\"function_call\",\"id\":\"b\",\"name\":\"g\",\"arguments\":\"{}\"}",
                completedText("tool_calls", "null"),
            },
        },
        .{
            .name = "text, refusal and a call in one chunk",
            .chunks = &.{ chunk("{\"content\":\"a\",\"refusal\":\"b\",\"tool_calls\":[" ++ call_open ++ "]}", "\"tool_calls\""), done_marker },
            .documents = &.{
                "{\"type\":\"text\",\"text\":\"a\"}",
                "{\"type\":\"refusal\",\"refusal\":\"b\"}",
                "{\"type\":\"function_call\",\"id\":\"call_1\",\"name\":\"lookup\",\"arguments\":\"{}\"}",
                completedText("tool_calls", "null"),
            },
        },
        .{
            .name = "text after a call",
            .chunks = &.{ chunk(callDelta(call_open), "null"), chunk("{\"content\":\"done\"}", "null"), stop_chunk, done_marker },
            .documents = &.{
                "{\"type\":\"function_call\",\"id\":\"call_1\",\"name\":\"lookup\",\"arguments\":\"{}\"}",
                "{\"type\":\"text\",\"text\":\"done\"}",
                completedText("stop", "null"),
            },
        },
        .{
            .name = "a lower index after a later call",
            .chunks = &.{ chunk(callDelta("{\"index\":1,\"id\":\"b\",\"function\":{\"name\":\"g\",\"arguments\":\"{}\"}}"), "null"), chunk(callDelta(call_open), "null") },
            .documents = &.{invalid(.invalid_provider_index)},
            .finish = .incomplete_provider_output,
        },
        .{
            .name = "a closed call's index again",
            .chunks = &.{ chunk(callDelta(call_open), "null"), chunk("{\"content\":\"x\"}", "null"), chunk(callDelta(call_open), "null") },
            .documents = &.{ "{\"type\":\"function_call\",\"id\":\"call_1\",\"name\":\"lookup\",\"arguments\":\"{}\"}", invalid(.invalid_provider_index) },
            .finish = .incomplete_provider_output,
        },
        .{
            .name = "a call without an id",
            .chunks = &.{chunk(callDelta("{\"index\":0,\"function\":{\"name\":\"f\"}}"), "null")},
            .documents = &.{invalid(.missing_provider_field)},
            .finish = .incomplete_provider_output,
        },
        .{
            .name = "a call with an empty name",
            .chunks = &.{chunk(callDelta("{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"\"}}"), "null")},
            .documents = &.{invalid(.empty_provider_identity)},
            .finish = .incomplete_provider_output,
        },
        .{
            .name = "length",
            .chunks = &.{ chunk("{\"content\":\"cut\"}", "\"length\""), usage_chunk, done_marker },
            .documents = &.{ "{\"type\":\"text\",\"text\":\"cut\"}", completedText("length", reported_usage) },
        },
        .{
            .name = "content_filter",
            .chunks = &.{ chunk("{}", "\"content_filter\""), done_marker },
            .documents = &.{completedText("content_filter", "null")},
        },
        .{
            .name = "an unknown finish reason",
            .chunks = &.{ chunk("{}", "\"function_call\""), done_marker },
            .documents = &.{completedText("other", "null")},
        },
        .{
            .name = "an error inside an open text",
            .chunks = &.{ chunk("{\"content\":\"Hi\"}", "null"), "{\"error\":{\"message\":\"busy\",\"type\":\"server_error\",\"code\":null}}" },
            .documents = &.{"{\"error\":{\"message\":\"busy\",\"type\":\"server_error\",\"code\":null}}"},
            .finish = .incomplete_provider_output,
        },
        .{
            .name = "no [DONE] after the finish",
            .chunks = &.{ chunk("{\"content\":\"Hi\"}", "\"stop\""), usage_chunk },
            .documents = &.{"{\"type\":\"text\",\"text\":\"Hi\"}"},
            .finish = .incomplete_provider_output,
        },
        .{
            .name = "the stream ends inside an item",
            .chunks = &.{chunk("{\"content\":\"Hi\"}", "null")},
            .documents = &.{},
            .finish = .provider_connection_closed,
        },
        .{
            .name = "[DONE] without a finish reason",
            .chunks = &.{ chunk("{\"content\":\"Hi\"}", "null"), done_marker },
            .documents = &.{invalid(.incomplete_provider_output)},
            .finish = .incomplete_provider_output,
        },
        .{
            .name = "content after the finish",
            .chunks = &.{ stop_chunk, chunk("{\"content\":\"late\"}", "null") },
            .documents = &.{invalid(.contradictory_provider_output)},
            .finish = .incomplete_provider_output,
        },
        .{
            .name = "a chunk after [DONE]",
            .chunks = &.{ stop_chunk, done_marker, usage_chunk },
            .documents = &.{ completedText("stop", "null"), invalid(.late_provider_output) },
            .finish = null,
        },
        .{
            .name = "a second choice",
            .chunks = &.{"{\"id\":\"c\",\"model\":\"m\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"a\"}},{\"index\":1,\"delta\":{\"content\":\"b\"}}]}"},
            .documents = &.{invalid(.invalid_provider_index)},
            .finish = .incomplete_provider_output,
        },
        .{
            .name = "a first choice with another index",
            .chunks = &.{"{\"id\":\"c\",\"model\":\"m\",\"choices\":[{\"index\":1,\"delta\":{\"content\":\"a\"}}]}"},
            .documents = &.{invalid(.invalid_provider_index)},
            .finish = .incomplete_provider_output,
        },
    };
    for (rows) |row| {
        errdefer std.debug.print("CC-6 row: {s}\n", .{row.name});
        var stream = begin(.assistant_response);
        var scratch: InterpretScratch = .{};
        var assembled: Assembled = .{};
        var raw_bytes: usize = 0;
        for (row.chunks) |data| {
            assembled.feed(&stream, &scratch, data);
            raw_bytes += data.len;
        }
        try std.testing.expectEqual(row.documents.len, assembled.count);
        for (row.documents, 0..) |want, at| try std.testing.expectEqualStrings(want, assembled.document(at));
        try std.testing.expectEqual(row.finish, finish(&stream));
        try std.testing.expect(assembled.fragment_bytes <= raw_bytes);
        try std.testing.expectEqual(@as(u64, 0), stream.progress.step);
    }
}

test "CC-7 a pass that closes an item answers no step, so the next pass answers it" {
    var stream = begin(.assistant_response);
    var scratch: InterpretScratch = .{};
    var out: codec_abi.Normalized = .{};
    const opened = chunk("{\"content\":\"a\"}", "null");
    normalize(&stream, &scratch, opened, &out);
    try std.testing.expect(!out.whole and !out.again);
    const both = chunk(callDelta("{\"index\":0,\"id\":\"a\",\"function\":{\"name\":\"f\"}}"), "\"tool_calls\"");
    const Want = struct { whole: bool, again: bool, step: u64 };
    for ([_]Want{
        .{ .whole = true, .again = true, .step = 0 },
        .{ .whole = false, .again = true, .step = 1 },
        .{ .whole = true, .again = true, .step = 1 },
        .{ .whole = false, .again = false, .step = 0 },
    }) |want| {
        normalize(&stream, &scratch, both, &out);
        try std.testing.expectEqual(want.whole, out.whole);
        try std.testing.expectEqual(want.again, out.again);
        try std.testing.expectEqual(want.step, stream.progress.step);
    }
}

fn span(start: u64, length: u64) Range {
    return .{ .start = start, .length = length };
}

fn stepEvent(what: ChunkStep, last: bool) StreamEvent {
    return .{ .chunk = .{ .meta = .{ .id = null, .model = null, .usage = null }, .step = .{ .what = what, .last = last } } };
}

fn callEvent(index: u64, arguments: ?Range, last: bool) StreamEvent {
    return stepEvent(.{ .call = .{ .index = index, .identity = .{ .named = .{ .id = span(1, 1), .name = span(2, 1) } }, .arguments = arguments } }, last);
}

test "CC-10 the stream's one transition decides what each event emits and the state it leaves" {
    const quiet: StreamEvent = .{ .chunk = .{ .meta = .{ .id = null, .model = null, .usage = null }, .step = null } };
    const text_open: Progress = .{ .open = .text };
    const call_0: Progress = .{ .open = .call, .call_index = 0, .next_call = 1 };
    const call_1: Progress = .{ .open = .call, .call_index = 1, .next_call = 2, .arguments = 2 };
    const finished: Progress = .{ .phase = .finished, .finish_reason = .stop };
    const done: Progress = .{ .phase = .done, .finish_reason = .stop };
    const Row = struct { name: []const u8, before: Progress, event: StreamEvent, emit: Emit, after: Progress, again: bool = false, discard: bool = false };
    const rows = [_]Row{
        .{ .name = "text then text", .before = text_open, .event = stepEvent(.{ .text = span(3, 2) }, true), .emit = .{ .append = span(3, 2) }, .after = text_open },
        .{ .name = "text then refusal", .before = text_open, .event = stepEvent(.{ .refusal = span(3, 2) }, true), .emit = .{ .close = .quote }, .after = .{}, .again = true },
        .{ .name = "nothing open, then refusal", .before = .{}, .event = stepEvent(.{ .refusal = span(3, 2) }, true), .emit = .{ .open = .{ .refusal = span(3, 2) } }, .after = .{ .open = .refusal } },
        .{ .name = "text then call", .before = text_open, .event = callEvent(0, null, true), .emit = .{ .close = .quote }, .after = .{}, .again = true },
        .{ .name = "call continues with fragmented arguments", .before = .{ .open = .call, .next_call = 1, .arguments = 3 }, .event = callEvent(0, span(5, 4), true), .emit = .{ .append = span(5, 4) }, .after = .{ .open = .call, .next_call = 1, .arguments = 7 } },
        .{ .name = "call continues without arguments", .before = call_0, .event = callEvent(0, null, true), .emit = .{ .append = null }, .after = call_0 },
        .{ .name = "call then a higher index closes an empty call as {}", .before = call_0, .event = callEvent(1, null, true), .emit = .{ .close = .empty_arguments }, .after = .{ .next_call = 1 }, .again = true },
        .{ .name = "call then a lower index is refused", .before = call_1, .event = callEvent(0, null, true), .emit = .{ .invalid = .invalid_provider_index }, .after = .{ .call_index = 1, .next_call = 2, .arguments = 2 }, .discard = true },
        .{ .name = "a closed call's index again is refused", .before = .{ .next_call = 1 }, .event = callEvent(0, null, true), .emit = .{ .invalid = .invalid_provider_index }, .after = .{ .next_call = 1 } },
        .{ .name = "first of two call entries in one chunk opens and asks again", .before = .{}, .event = callEvent(0, span(4, 2), false), .emit = .{ .open = .{ .call = .{ .id = span(1, 1), .name = span(2, 1), .arguments = span(4, 2) } } }, .after = .{ .open = .call, .next_call = 1, .arguments = 2, .step = 1 }, .again = true },
        .{ .name = "second call entry closes the first without answering its step", .before = .{ .open = .call, .next_call = 1, .arguments = 2, .step = 1 }, .event = callEvent(1, null, true), .emit = .{ .close = .quote }, .after = .{ .next_call = 1, .arguments = 2, .step = 1 }, .again = true },
        .{ .name = "second call entry then opens and ends the chunk", .before = .{ .next_call = 1, .arguments = 2, .step = 1 }, .event = callEvent(1, null, true), .emit = .{ .open = .{ .call = .{ .id = span(1, 1), .name = span(2, 1), .arguments = null } } }, .after = .{ .open = .call, .call_index = 1, .next_call = 2 } },
        .{ .name = "a call whose identity is refused when it opens", .before = .{}, .event = stepEvent(.{ .call = .{ .index = 0, .identity = .{ .refused = .empty_provider_identity }, .arguments = null } }, true), .emit = .{ .invalid = .empty_provider_identity }, .after = .{} },
        .{ .name = "a refused identity on a continuing call is not read", .before = call_0, .event = stepEvent(.{ .call = .{ .index = 0, .identity = .{ .refused = .missing_provider_field }, .arguments = span(4, 1) } }, true), .emit = .{ .append = span(4, 1) }, .after = .{ .open = .call, .next_call = 1, .arguments = 1 } },
        .{ .name = "finish with an open item closes it first", .before = text_open, .event = stepEvent(.{ .finish = .stop }, true), .emit = .{ .close = .quote }, .after = .{}, .again = true },
        .{ .name = "finish with an empty call closes it as {}", .before = call_0, .event = stepEvent(.{ .finish = .tool_calls }, true), .emit = .{ .close = .empty_arguments }, .after = .{ .next_call = 1 }, .again = true },
        .{ .name = "finish with nothing open records the reason", .before = .{}, .event = stepEvent(.{ .finish = .stop }, true), .emit = .nothing, .after = finished },
        .{ .name = "a step after the finish contradicts it", .before = finished, .event = stepEvent(.{ .text = span(3, 2) }, true), .emit = .{ .invalid = .contradictory_provider_output }, .after = finished },
        .{ .name = "a quiet chunk after the finish", .before = finished, .event = quiet, .emit = .nothing, .after = finished },
        .{ .name = "[DONE] before the finish", .before = text_open, .event = .done, .emit = .{ .invalid = .incomplete_provider_output }, .after = .{}, .discard = true },
        .{ .name = "[DONE] after the finish completes", .before = finished, .event = .done, .emit = .complete, .after = done },
        .{ .name = "[DONE] twice", .before = done, .event = .done, .emit = .{ .invalid = .late_provider_output }, .after = done },
        .{ .name = "a chunk after done", .before = done, .event = quiet, .emit = .{ .invalid = .late_provider_output }, .after = done },
        .{ .name = "an error body after done", .before = done, .event = .failed, .emit = .{ .invalid = .late_provider_output }, .after = done },
        .{ .name = "an error body mid-item passes through and discards the item", .before = text_open, .event = .failed, .emit = .pass_error, .after = .{}, .discard = true },
        .{ .name = "a parse failure mid-item discards the item", .before = .{ .open = .text, .step = 1 }, .event = .{ .invalid = .malformed_provider_output }, .emit = .{ .invalid = .malformed_provider_output }, .after = .{}, .discard = true },
    };
    for (rows) |row| {
        errdefer std.debug.print("CC-10 row: {s}\n", .{row.name});
        const move = row.before.next(row.event);
        try std.testing.expectEqualDeep(row.emit, move.emit);
        try std.testing.expectEqualDeep(row.after, move.after);
        try std.testing.expectEqual(row.again, move.again);
        try std.testing.expectEqual(row.discard, move.discard);
    }
}

test "CC-11 the longest completed record fits its buffer" {
    var stream = begin(.assistant_response);
    stream.id.set(&@as([max_id_bytes]u8, @splat('i')));
    stream.model.set(&@as([codec_abi.max_model_bytes]u8, @splat('m')));
    stream.usage = .{ .prompt = std.math.maxInt(i64), .cached = std.math.maxInt(i64), .completion = std.math.maxInt(i64) };
    var longest: Finish = .none;
    for (std.enums.values(Finish)) |reason| {
        if (@tagName(reason).len > @tagName(longest).len) longest = reason;
    }
    stream.progress.finish_reason = longest;
    var tail: [max_completed_bytes]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&tail);
    try writeCompleted(&stream, &writer);
}

test "CC-8 each document interprets to its item, completion or failure" {
    const Want = union(enum) { message: codec_abi.PartKind, call, completed: ?codec_abi.Usage, absent, failed: struct { reason: Reason, refusal: ?codec_abi.Refusal = null } };
    const Row = struct { document: []const u8, operation: codec_abi.Operation = .assistant_response, want: Want };
    const call = "{\"type\":\"function_call\",\"id\":\"call_1\",\"name\":\"lookup\",\"arguments\":\"{\\\"q\\\":1}\"}";
    const rows = [_]Row{
        .{ .document = "{\"type\":\"text\",\"text\":\"Hi\"}", .want = .{ .message = .output_text } },
        .{ .document = "{\"type\":\"refusal\",\"refusal\":\"no\"}", .want = .{ .message = .refusal } },
        .{ .document = call, .want = .call },
        .{ .document = call, .operation = .compaction, .want = .{ .failed = .{ .reason = .unsupported_provider_output } } },
        .{ .document = completedText("stop", reported_usage), .want = .{ .completed = .{ .uncached = 8, .cache_read = 4, .cache_write = 0, .output = 5 } } },
        .{ .document = completedText("tool_calls", "{\"prompt_tokens\":3,\"completion_tokens\":2,\"prompt_tokens_details\":{\"cached_tokens\":null}}"), .want = .{ .completed = .{ .uncached = 3, .cache_read = 0, .cache_write = 0, .output = 2 } } },
        .{ .document = completedText("stop", "{\"prompt_tokens\":3,\"completion_tokens\":null,\"prompt_tokens_details\":{\"cached_tokens\":null}}"), .want = .{ .completed = null } },
        .{ .document = completedText("stop", "null"), .want = .absent },
        .{ .document = completedText("length", "null"), .want = .absent },
        .{ .document = completedText("content_filter", "null"), .want = .{ .failed = .{ .reason = .reported_provider_failure, .refusal = .policy } } },
        .{ .document = completedText("other", "null"), .want = .{ .failed = .{ .reason = .unsupported_response_status } } },
        .{ .document = invalid(.invalid_provider_index), .want = .{ .failed = .{ .reason = .invalid_provider_index } } },
        .{ .document = "{\"error\":{\"message\":\"Too long.\",\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\"}}", .want = .{ .failed = .{ .reason = .context_overflow } } },
        .{ .document = "{\"error\":{\"message\":\"busy\",\"type\":\"server_error\",\"code\":null}}", .want = .{ .failed = .{ .reason = .reported_provider_failure } } },
    };
    for (rows, 0..) |row, at| {
        errdefer std.debug.print("CC-8 row {d}\n", .{at});
        var stream = begin(row.operation);
        var scratch: InterpretScratch = .{};
        const event = interpretEvent(&stream, &scratch, row.document);
        switch (row.want) {
            .message => |kind| {
                const output = event.what.item;
                try std.testing.expectEqual(codec_abi.OutputKind.message, output.kind);
                var cursor = output.members;
                const part = nextMember(row.document, &cursor).?.part;
                try std.testing.expectEqual(kind, part.kind);
                try std.testing.expect(nextMember(row.document, &cursor).? == .part_end);
                try std.testing.expectEqual(@as(?codec_abi.Member, null), nextMember(row.document, &cursor));
            },
            .call => {
                const output = event.what.item;
                try std.testing.expectEqual(codec_abi.OutputKind.function_call, output.kind);
                try std.testing.expectEqualStrings("lookup", rangeBytes(row.document, output.call[0]));
                try std.testing.expectEqualStrings("call_1", rangeBytes(row.document, output.call[1]));
                try std.testing.expectEqualStrings("{\\\"q\\\":1}", rangeBytes(row.document, output.call[2]));
                var cursor = output.members;
                try std.testing.expectEqual(@as(?codec_abi.Member, null), nextMember(row.document, &cursor));
            },
            .completed => |counts| {
                const done_event = event.what.completed;
                try std.testing.expectEqualStrings("chatcmpl-1", rangeBytes(row.document, done_event.response_id));
                try std.testing.expectEqualStrings("m", rangeBytes(row.document, done_event.served_model.?));
                try std.testing.expectEqual(counts, done_event.usage.report.counts);
            },
            .absent => try std.testing.expect(event.what.completed.usage == .absent),
            .failed => |failed| {
                try std.testing.expectEqual(failed.reason, event.what.failed.reason);
                try std.testing.expectEqual(failed.refusal, event.what.failed.refusal);
            },
        }
    }
}

test "CC-9 an imported reply frames as chunks and [DONE], and reasoning is foreign" {
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    const call: import_transcript.Reply = .{ .call = .{ .call_id = "c", .name = "f", .arguments = "{}", .outcome = .succeeded, .parts = &.{} } };
    try frameImport(std.testing.allocator, &writer, "m", &.{ .{ .text = "hi" }, call });
    var stream = begin(.assistant_response);
    var scratch: InterpretScratch = .{};
    var assembled: Assembled = .{};
    var lines = std.mem.splitSequence(u8, writer.buffered(), "\n\n");
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        assembled.feed(&stream, &scratch, line["data: ".len..]);
    }
    try std.testing.expectEqual(@as(usize, 3), assembled.count);
    try std.testing.expectEqualStrings("{\"type\":\"text\",\"text\":\"hi\"}", assembled.document(0));
    try std.testing.expectEqualStrings("{\"type\":\"function_call\",\"id\":\"c\",\"name\":\"f\",\"arguments\":\"{}\"}", assembled.document(1));
    try std.testing.expectEqual(@as(?Reason, null), finish(&stream));
    writer = .fixed(&buffer);
    try std.testing.expectError(error.ForeignReasoning, frameImport(std.testing.allocator, &writer, "m", &.{.{ .reasoning = "{}" }}));
}
