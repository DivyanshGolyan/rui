const std = @import("std");
const codec_abi = @import("../codec_abi.zig");

const no_calls_in_words = "{\"type\":\"text\",\"text\":\"" ++ codec_abi.summary_without_calls ++ "\"}";
const image_withheld = "{\"type\":\"text\",\"text\":\"[An image was returned here; this request format cannot send images in a tool result.]\"}";

const Messages = enum(u8) {
    unopened,
    first,
    comma,
};

const Open = enum(u8) { none, user, assistant_content, assistant_calls, tool };

pub const Carry = struct {
    messages: Messages = .unopened,
    open: Open = .none,
    part_comma: bool = false,
    tools_open: bool = false,
};

pub fn initial(starting_effort: ?codec_abi.Effort) Carry {
    _ = starting_effort;
    return .{};
}

pub const Encoder = struct {
    carry: Carry,
    effort: ?codec_abi.Effort = null,
    effort_seen: bool = false,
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
                    self.carry.messages = .comma;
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
                .compaction, .web_search_call => return error.Declined,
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
                self.effort = effort;
                self.effort_seen = true;
            },
            .effort_update => |effort| {
                self.effort = effort;
                self.effort_seen = true;
            },
            .declare_open, .declared_tool, .declare_close, .compaction_trigger, .web_search => return error.Declined,
            .history_start => if (self.carry.messages == .unopened) {
                out.literal(",\"messages\":[");
                self.carry.messages = .first;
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
                if (!self.effort_seen) return error.Declined;
                if (self.carry.tools_open) {
                    out.literal("]");
                    self.carry.tools_open = false;
                }
                if (self.effort) |effort| out.literal(effortField(effort));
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
        self.carry.messages = .comma;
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
    step(settingsItem(), 0b1, .{ "gpt-x", "", "" }),
    step(.{ .operation = .high }, 0, no_strings),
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
    step(.tools_start, 0, no_strings),
    step(.tool, 0b111, .{ "lookup", "Look up", "{\"type\":\"object\"}" }),
    step(.text_format, 0b1, .{ "{\"type\":\"object\"}", "", "" }),
    step(.request_end, 0, no_strings),
};

test "CC-1 a whole request encodes to its exact Chat Completions body" {
    try expectEncoding(&request_steps, "{\"model\":\"gpt-x\",\"stream\":true,\"stream_options\":{\"include_usage\":true},\"prompt_cache_key\":\"rui\"," ++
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
        var second: Encoder = .{ .carry = first.carry, .effort = first.effort, .effort_seen = first.effort_seen };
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
    for ([_]codec_abi.Item{ .compaction_trigger, .web_search, .declare_open, openedOutput(.compaction), openedOutput(.web_search_call) }) |item| {
        try std.testing.expectError(error.Declined, encoder.encodeItem(&.{ .item = item, .handles = 0 }, &pieces));
    }
}
