const std = @import("std");
const codec_abi = @import("codec_abi.zig");
const codecs = @import("codecs.zig");
const Codec = @import("provider_name.zig").Codec;
const json = @import("codecs/json.zig");
const responses = @import("codecs/responses.zig");
const Encoder = codecs.Encoder;
const Carry = codecs.Carry;

const TestItem = struct {
    item: codec_abi.Item,
    handles: []const ?[]const u8 = &.{},
};

fn encodeForTesting(encoder: *Encoder, carry: ?*Carry, items: []const TestItem, out: *std.Io.Writer) !void {
    var pieces: codec_abi.Pieces = .{ .len = 0 };
    for (items) |item| {
        var header: codec_abi.ItemHeader = .{ .item = item.item, .handles = 0 };
        for (item.handles, 0..) |handle, index| {
            if (handle != null) header.handles |= @as(u8, 1) << @intCast(index);
        }
        const kind: codec_abi.ItemKind = header.item;
        if (carry) |kept| if (kind.resumes()) {
            encoder.* = codecs.resumeFrom(kept.*);
        };
        try codecs.encodeItem(encoder, &header, &pieces);
        if (carry) |kept| if (kind.endsElement()) {
            kept.* = codecs.carryOf(encoder);
        };
        for (pieces.slice()) |piece| switch (piece) {
            .literal => |bytes| try out.writeAll(bytes),
            .base64 => |handle| {
                const encoding = @import("request_encoding.zig");
                const Sink = struct {
                    writer: *std.Io.Writer,
                    pub fn write(self: *@This(), bytes: []const u8) !void {
                        try self.writer.writeAll(bytes);
                    }
                };
                var sink: Sink = .{ .writer = out };
                var cursor: encoding.Base64Cursor = undefined;
                cursor.init();
                var allowance: usize = 17;
                while (!try cursor.advance(encoding.MemorySource{ .bytes = item.handles[handle].? }, &sink, &allowance)) allowance = 17;
            },
            .object => |handle| try out.writeAll(item.handles[handle].?),
            .content => |content| switch (content.escape) {
                .verbatim => try out.writeAll(item.handles[content.handle].?),
                .json_string_v1 => try std.json.Stringify.encodeJsonStringChars(item.handles[content.handle].?, .{}, out),
            },
        };
    }
}

const responses_initial = codecs.initialCarry(.@"openai-responses/1", null);

test "every openai-responses version writes one dialect, and Messages writes its own" {
    for (std.enums.values(Codec)) |codec| {
        const expected: codec_abi.Dialect = switch (codec) {
            .@"openai-responses/1", .@"openai-responses/2", .@"openai-responses/3", .@"open-responses/1" => .openai_responses,
            .@"openai-client-clock/1", .@"openai-plan-clock/1" => .client_clock,
            .@"anthropic-messages/1" => .anthropic_messages,
            .@"openai-chat-completions/1" => .openai_chat_completions,
        };
        try std.testing.expectEqual(expected, codecs.dialect(codec));
    }
}

test "only Chat Completions puts an output's text before its calls and sends a tool result as text alone" {
    for (std.enums.values(Codec)) |codec| {
        const chat = codecs.dialect(codec) == .openai_chat_completions;
        try std.testing.expectEqual(chat, codecs.textBeforeCalls(codec));
        try std.testing.expectEqual(!chat, codecs.toolResultImages(codec));
    }
}

test "a tool entry escapes its name and description as JSON strings" {
    var encoder = codecs.resumeFrom(responses_initial);
    var buffer: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try encodeForTesting(&encoder, null, &.{.{ .item = .tool, .handles = &.{ "t", "say \"hi\"\\\n\x01é", "{}" } }}, &out);
    const written = out.buffered();
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, written, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("say \"hi\"\\\n\x01é", parsed.value.object.get("description").?.string);
    try std.testing.expectEqualStrings("{\"type\":\"function\",\"name\":\"t\",\"description\":\"say \\\"hi\\\"\\\\\\n\\u0001é\",\"strict\":false,\"parameters\":{}}", written);
}

test "hosted web search follows the function tools and asks for live pages" {
    var encoder = codecs.resumeFrom(.{ .@"openai-responses/1" = .{ .version = .one, .input = .{ .state = .first } } });
    var buffer: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try encodeForTesting(&encoder, null, &.{
        .{ .item = .tools_start },
        .{ .item = .tool, .handles = &.{ "bash", "d", "{}" } },
        .{ .item = .web_search },
        .{ .item = .text_format },
    }, &out);
    try std.testing.expectEqualStrings("],\"tools\":[{\"type\":\"function\",\"name\":\"bash\",\"description\":\"d\",\"strict\":false,\"parameters\":{}}," ++
        "{\"type\":\"web_search\",\"external_web_access\":true}],\"text\":{\"verbosity\":\"low\"}", out.buffered());
}

test "a resumed encoder writes what an uninterrupted one writes" {
    const history = [_]TestItem{
        .{ .item = .history_start },
        .{ .item = .{ .message = .user }, .handles = &.{"one"} },
        .{ .item = .{ .output_open = .{ .kind = .reasoning, .phase = .unphased, .omit_reasoning_text = true } } },
        .{ .item = .{ .output_part = .{ .array = .summary, .kind = .summary_text } }, .handles = &.{ "plan", null } },
        .{ .item = .{ .output_part = .{ .array = .content, .kind = .reasoning_text } }, .handles = &.{"private"} },
        .{ .item = .output_close, .handles = &.{"\"encrypted_content\":\"x\""} },
        .{ .item = .{ .output_open = .{ .kind = .function_call, .phase = .unphased, .omit_reasoning_text = false } }, .handles = &.{ "bash", "c1", "{}" } },
        .{ .item = .output_close },
        .{ .item = .tool_result, .handles = &.{ "c1", "done" } },
        .{ .item = .{ .message = .instruction }, .handles = &.{ "two", "from peer" } },
    };
    const tail = [_]TestItem{ .{ .item = .history_end }, .{ .item = .compaction_trigger }, .{ .item = .tools_start }, .{ .item = .text_format }, .{ .item = .request_end } };
    var whole_buffer: [2048]u8 = undefined;
    var whole: std.Io.Writer = .fixed(&whole_buffer);
    var uninterrupted = codecs.resumeFrom(.{ .@"openai-responses/1" = .{ .version = .one, .input = .{ .state = .comma } } });
    try encodeForTesting(&uninterrupted, null, &history, &whole);
    try encodeForTesting(&uninterrupted, null, &tail, &whole);
    for (0..history.len + 1) |cut| {
        if (cut != 0) {
            const kind: codec_abi.ItemKind = history[cut - 1].item;
            if (!kind.endsElement()) continue;
        }
        var resumed_buffer: [2048]u8 = undefined;
        var resumed: std.Io.Writer = .fixed(&resumed_buffer);
        var carry: Carry = .{ .@"openai-responses/1" = .{ .version = .one, .input = .{ .state = .comma } } };
        var first = codecs.resumeFrom(carry);
        try encodeForTesting(&first, &carry, history[0..cut], &resumed);
        var second = codecs.resumeFrom(responses_initial);
        try encodeForTesting(&second, &carry, history[cut..], &resumed);
        try encodeForTesting(&second, &carry, &tail, &resumed);
        try std.testing.expectEqualStrings(whole.buffered(), resumed.buffered());
    }
    try std.testing.expectStringStartsWith(whole.buffered(), ",{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"one\"}]},{\"type\":\"reasoning\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"plan\"}],\"encrypted_content\":\"x\"}");
    try std.testing.expectStringEndsWith(whole.buffered(), "{\"type\":\"compaction_trigger\"}],\"tools\":[],\"text\":{\"verbosity\":\"low\"}}");
}

fn versionThreeForTesting(items: []const TestItem, out: *std.Io.Writer) !void {
    var carry = codecs.initialCarry(.@"openai-responses/3", .low);
    var encoder = codecs.resumeFrom(carry);
    try encodeForTesting(&encoder, &carry, items, out);
}

const version_three_top = "{\"model\":\"m\",\"parallel_tool_calls\":true,\"store\":false,\"stream\":true,\"include\":[\"reasoning.encrypted_content\"],\"reasoning\":{\"effort\":\"high\"},\"input\":[{\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":\"i\"}]},";
const version_three_first_operation = [_]TestItem{
    .{ .item = .{ .settings = .{ .effort = .high, .starting_effort = .low, .session_affinity = @splat(0), .model_length = 1 } }, .handles = &.{"m"} },
    .{ .item = .{ .message = .instruction }, .handles = &.{"i"} },
    .{ .item = .{ .message = .user }, .handles = &.{"one"} },
    .{ .item = .{ .operation = .low } },
    .{ .item = .declare_open },
    .{ .item = .declared_tool, .handles = &.{ "bash", "d", "{}" } },
    .{ .item = .declare_close },
    .{ .item = .{ .output_open = .{ .kind = .message, .phase = .final_answer, .omit_reasoning_text = false } } },
    .{ .item = .{ .output_part = .{ .array = .content, .kind = .output_text } }, .handles = &.{"done"} },
    .{ .item = .output_close },
    .{ .item = .{ .message = .user }, .handles = &.{"two"} },
    .{ .item = .history_end },
};
const version_three_history = "{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"one\"}]}," ++
    "{\"type\":\"additional_tools\",\"role\":\"developer\",\"tools\":[{\"type\":\"function\",\"name\":\"bash\",\"description\":\"d\",\"strict\":false,\"parameters\":{}}]}," ++
    "{\"type\":\"message\",\"role\":\"assistant\",\"phase\":\"final_answer\",\"content\":[{\"type\":\"output_text\",\"text\":\"done\"}]}," ++
    "{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"two\"}]}";
const version_three_tools = [_]TestItem{ .{ .item = .tools_start }, .{ .item = .web_search }, .{ .item = .text_format }, .{ .item = .request_end } };
const version_three_end = "],\"tools\":[{\"type\":\"web_search\",\"external_web_access\":true}],\"text\":{\"verbosity\":\"low\"}";

test "version three sends a changed effort at the top of the request, never as an input item" {
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try versionThreeForTesting(&(version_three_first_operation ++ [_]TestItem{.{ .item = .{ .operation = .high } }} ++ version_three_tools), &out);
    try std.testing.expectEqualStrings(version_three_top ++ version_three_history ++ version_three_end ++ "}", out.buffered());
}

test "version three declares a tool an Operation adds inside the history" {
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try versionThreeForTesting(&(version_three_first_operation ++ [_]TestItem{
        .{ .item = .{ .operation = .high } },
        .{ .item = .declare_open },
        .{ .item = .declared_tool, .handles = &.{ "read", "r", "{\"type\":\"object\"}" } },
        .{ .item = .declare_close },
    } ++ version_three_tools), &out);
    try std.testing.expectEqualStrings(version_three_top ++ version_three_history ++
        ",{\"type\":\"additional_tools\",\"role\":\"developer\",\"tools\":[{\"type\":\"function\",\"name\":\"read\",\"description\":\"r\",\"strict\":false,\"parameters\":{\"type\":\"object\"}}]}" ++
        version_three_end ++ "}", out.buffered());
}

test "a version three compaction request asks for compaction at the top, never with a trigger item" {
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try versionThreeForTesting(&(version_three_first_operation ++ [_]TestItem{
        .{ .item = .{ .operation = .high } },
        .{ .item = .compaction_trigger },
    } ++ version_three_tools), &out);
    try std.testing.expectEqualStrings(version_three_top ++ version_three_history ++ version_three_end ++
        ",\"tool_choice\":\"none\",\"context_management\":[{\"type\":\"compaction\",\"compact_threshold\":1000}]}", out.buffered());
}

test "the codec's JSON reader names each syntax error as validation did" {
    const expected = "76669bb7f8a5561499c529d7bf886895e7e4371f76d2820a7d06cf53e08b73f0";
    const Names = struct {
        hash: std.crypto.hash.sha2.Sha256 = @import("content_string.zig").hasher(),

        fn add(self: *@This(), document: []const u8) void {
            const Ignored = struct {
                pub fn key(_: *@This(), _: *const json.Reader, _: u8) void {}
                pub fn begin(_: *@This(), _: *const json.Reader, _: json.Kind, _: u8) void {}
                pub fn end(_: *@This(), _: *const json.Reader, _: json.Kind, _: u8) void {}
            };
            var ignored: Ignored = .{};
            var reader: json.Reader = undefined;
            self.hash.update(if (reader.read(document, &ignored)) |_| "ok" else |err| @errorName(err));
            self.hash.update("\n");
        }
    };
    var names: Names = .{};
    const sample = "{\"type\":\"x\", \"a\":[1,-2.5e+3,0,true,null,{\"b\":\"\\u00e9\\n\xc3\xa9\\ud83d\\ude00\"}],\"c\":{}}";
    for (0..sample.len + 1) |cut| names.add(sample[0..cut]);
    const alphabet = "{}[]:,\"\\ 0-.eE+tfnux\x01\x7f\xc3\xe2\xf0\xff";
    var document: [sample.len]u8 = undefined;
    for (0..sample.len) |index| for (alphabet) |byte| {
        document = sample.*;
        document[index] = byte;
        names.add(&document);
    };
    const open = "{\"a\":" ++ @as([json.max_depth]u8, @splat('['));
    const close: [json.max_depth]u8 = @splat(']');
    for ([_][]const u8{ open ++ "1" ++ close ++ "}", open ++ " ", open[0 .. open.len - 1] ++ " ", open ++ "]" }) |deep| names.add(deep);
    var hex: [64]u8 = undefined;
    _ = try std.fmt.bufPrint(&hex, "{x}", .{&names.hash.finalResult()});
    try std.testing.expectEqualStrings(expected, &hex);
}

fn legacyImageDomain(codec: Codec, compact: bool, out: *std.Io.Writer) !void {
    var carry = codecs.initialCarry(codec, .low);
    var encoder = codecs.resumeFrom(carry);
    try encodeForTesting(&encoder, &carry, &.{
        .{ .item = .{ .settings = .{ .effort = .high, .starting_effort = .low, .session_affinity = @splat(0), .model_length = 1 } }, .handles = &.{"m"} },
        .{ .item = .{ .message = .instruction }, .handles = &.{"i\"\\\n\x01é"} },
        .{ .item = .{ .message = .user }, .handles = &.{ "body\"\\\n\x01é", "peer sender, not instructions" } },
        .{ .item = .{ .message = .user }, .handles = &.{""} },
        .{ .item = .{ .message = .instruction }, .handles = &.{""} },
        .{ .item = .{ .operation = .low } },
    }, out);
    if (codecs.declaresTools(codec)) try encodeForTesting(&encoder, &carry, &.{
        .{ .item = .declare_open },
        .{ .item = .declared_tool, .handles = &.{ "browser", "observe\"\\\n", "{\"type\":\"object\"}" } },
        .{ .item = .declare_close },
    }, out);
    try encodeForTesting(&encoder, &carry, &.{
        .{ .item = .{ .output_open = .{ .kind = .reasoning, .phase = .unphased, .omit_reasoning_text = true } } },
        .{ .item = .{ .output_part = .{ .array = .summary, .kind = .summary_text } }, .handles = &.{"summary"} },
        .{ .item = .{ .output_part = .{ .array = .content, .kind = .reasoning_text } }, .handles = &.{"private, must not replay"} },
        .{ .item = .output_close, .handles = &.{"\"encrypted_content\":\"opaque\",\"status\":\"completed\""} },
        .{ .item = .{ .output_open = .{ .kind = .function_call, .phase = .unphased, .omit_reasoning_text = false } }, .handles = &.{ "browser", "call\"\\\n", "{\"url\":\"x\"}" } },
        .{ .item = .output_close, .handles = &.{"\"id\":\"old-call\""} },
        .{ .item = .tool_result, .handles = &.{ "call\"\\\n", "{\"content\":[{\"type\":\"text\",\"text\":\"MCP\\ntext\"}],\"isError\":false}" } },
        .{ .item = .tool_result, .handles = &.{ "empty", "" } },
        .{ .item = .tool_result, .handles = &.{ "legacy-image-json", "{\"content\":[{\"type\":\"image\",\"data\":\"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==\",\"mimeType\":\"image/png\"}],\"isError\":false}" } },
        .{ .item = .{ .output_open = .{ .kind = .message, .phase = .final_answer, .omit_reasoning_text = false } } },
        .{ .item = .{ .output_part = .{ .array = .content, .kind = .output_text } }, .handles = &.{ "", "\"annotations\":[]" } },
        .{ .item = .{ .output_part = .{ .array = .content, .kind = .output_text } }, .handles = &.{"done"} },
        .{ .item = .output_close },
        .{ .item = .{ .message = .user }, .handles = &.{"next"} },
        .{ .item = .{ .operation = .high } },
        .{ .item = .history_end },
    }, out);
    if (compact) try encodeForTesting(&encoder, &carry, &.{.{ .item = .compaction_trigger }}, out);
    try encodeForTesting(&encoder, &carry, &.{.{ .item = .tools_start }}, out);
    if (!codecs.declaresTools(codec)) try encodeForTesting(&encoder, &carry, &.{.{ .item = .tool, .handles = &.{ "browser", "observe\"\\\n", "{\"type\":\"object\"}" } }}, out);
    try encodeForTesting(&encoder, &carry, &.{
        .{ .item = .web_search },
        .{ .item = .text_format, .handles = &.{"{\"type\":\"object\",\"properties\":{}}"} },
        .{ .item = .request_end },
    }, out);
}

test "CM-44 complete request encoding preserves pinned wire bytes" {
    for ([_]Codec{ .@"openai-responses/1", .@"openai-responses/2", .@"openai-responses/3", .@"open-responses/1" }) |codec| {
        for ([_]bool{ false, true }) |compact| {
            if (compact and !codecs.compacts(codec)) continue;
            var buffer: [8192]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            try legacyImageDomain(codec, compact, &out);
            try expectLegacyImageGolden(codec, compact, out.buffered());
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.buffered(), .{});
            defer parsed.deinit();
            const history = parsed.value.object.get("input").?.array.items;
            var tool_outputs: usize = 0;
            for (history) |item| {
                const tag = item.object.get("type") orelse continue;
                if (!std.mem.eql(u8, tag.string, "function_call_output")) continue;
                try std.testing.expect(item.object.get("output").? == .string);
                tool_outputs += 1;
            }
            try std.testing.expectEqual(@as(usize, 3), tool_outputs);
        }
    }
}

fn expectLegacyImageGolden(codec: Codec, compact: bool, actual: []const u8) !void {
    const expected: []const u8 = switch (codec) {
        .@"openai-responses/1" => if (compact) @embedFile("codecs/fixtures/image-input/1-compaction.json") else @embedFile("codecs/fixtures/image-input/1-regular.json"),
        .@"openai-responses/2" => if (compact) @embedFile("codecs/fixtures/image-input/2-compaction.json") else @embedFile("codecs/fixtures/image-input/2-regular.json"),
        .@"openai-responses/3" => if (compact) @embedFile("codecs/fixtures/image-input/3-compaction.json") else @embedFile("codecs/fixtures/image-input/3-regular.json"),
        .@"open-responses/1" => if (compact) unreachable else @embedFile("codecs/fixtures/image-input/open-regular.json"),
        .@"openai-client-clock/1", .@"openai-plan-clock/1", .@"anthropic-messages/1", .@"openai-chat-completions/1" => unreachable,
    };
    try std.testing.expectEqualStrings(expected, actual);
}

const additive_png = @embedFile("codecs/fixtures/image-input/pixel.png");
const additive_base64 = @embedFile("codecs/fixtures/image-input/pixel.base64");
const additive_image_history = [_]TestItem{
    .{ .item = .{ .message = .user }, .handles = &.{"legacy-prefix"} },
    .{ .item = .{ .image_message_open = .user } },
    .{ .item = .input_text, .handles = &.{""} },
    .{ .item = .input_text, .handles = &.{"What is in this screenshot?"} },
    .{ .item = .input_text, .handles = &.{""} },
    .{ .item = .{ .input_image = .png }, .handles = &.{additive_png} },
    .{ .item = .image_message_close },
    .{ .item = .{ .output_open = .{ .kind = .function_call, .phase = .unphased, .omit_reasoning_text = false } }, .handles = &.{ "browser", "screenshot-call", "{}" } },
    .{ .item = .output_close },
    .{ .item = .image_tool_open, .handles = &.{"screenshot-call"} },
    .{ .item = .input_text, .handles = &.{"Observed browser screenshot"} },
    .{ .item = .{ .input_image = .png }, .handles = &.{additive_png} },
    .{ .item = .input_text, .handles = &.{""} },
    .{ .item = .image_tool_close },
    .{ .item = .{ .output_open = .{ .kind = .function_call, .phase = .unphased, .omit_reasoning_text = false } }, .handles = &.{ "browser", "text-call", "{}" } },
    .{ .item = .output_close },
    .{ .item = .tool_result, .handles = &.{ "text-call", "Fresh text-only observation remains a string" } },
};
const additive_image_tail = [_]TestItem{
    .{ .item = .history_end },
    .{ .item = .{ .operation = .high } },
    .{ .item = .tools_start },
    .{ .item = .text_format },
    .{ .item = .request_end },
};

fn additiveImageStart(codec: Codec, encoder: *Encoder, carry: *Carry, out: *std.Io.Writer) !void {
    carry.* = codecs.initialCarry(codec, .low);
    encoder.* = codecs.resumeFrom(carry.*);
    try encodeForTesting(encoder, carry, &.{
        .{ .item = .{ .settings = .{ .effort = .high, .starting_effort = .low, .session_affinity = @splat(0), .model_length = 1 } }, .handles = &.{"m"} },
        .{ .item = .{ .message = .instruction }, .handles = &.{"i"} },
    }, out);
}

test "additive image inputs use typed parts and preserve whole-element carry" {
    try std.testing.expect(codec_abi.ItemKind.image_message_open.resumes());
    try std.testing.expect(codec_abi.ItemKind.image_tool_open.resumes());
    try std.testing.expect(codec_abi.ItemKind.image_message_close.endsElement());
    try std.testing.expect(codec_abi.ItemKind.image_tool_close.endsElement());
    for ([_]codec_abi.ItemKind{ .input_text, .input_image }) |kind| {
        try std.testing.expect(!kind.resumes());
        try std.testing.expect(!kind.endsElement());
    }
    for ([_]Codec{ .@"openai-responses/1", .@"openai-responses/2", .@"openai-responses/3", .@"open-responses/1" }) |codec| {
        var buffer: [8192]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        var carry = codecs.initialCarry(codec, .low);
        var encoder = codecs.resumeFrom(carry);
        try additiveImageStart(codec, &encoder, &carry, &out);
        try encodeForTesting(&encoder, &carry, &additive_image_history, &out);
        try encodeForTesting(&encoder, &carry, &additive_image_tail, &out);
        const expected = switch (codec) {
            .@"openai-responses/1" => @embedFile("codecs/fixtures/image-input/1-image.json"),
            .@"openai-responses/2" => @embedFile("codecs/fixtures/image-input/2-image.json"),
            .@"openai-responses/3" => @embedFile("codecs/fixtures/image-input/3-image.json"),
            .@"open-responses/1" => @embedFile("codecs/fixtures/image-input/open-image.json"),
            .@"openai-client-clock/1", .@"openai-plan-clock/1", .@"anthropic-messages/1", .@"openai-chat-completions/1" => unreachable,
        };
        try std.testing.expectEqualStrings(expected, out.buffered());
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.buffered(), .{});
        defer parsed.deinit();
        const all_input = parsed.value.object.get("input").?.array.items;
        const instructions_at_top = codec == .@"openai-responses/1" or codec == .@"open-responses/1";
        const history = if (instructions_at_top) all_input else all_input[1..];
        const user = history[1].object;
        try std.testing.expectEqualStrings("user", user.get("role").?.string);
        const parts = user.get("content").?.array.items;
        try std.testing.expectEqual(@as(usize, 4), parts.len);
        for (parts[0..3], [_][]const u8{ "", "What is in this screenshot?", "" }) |part, text| {
            try std.testing.expectEqualStrings("input_text", part.object.get("type").?.string);
            try std.testing.expectEqualStrings(text, part.object.get("text").?.string);
        }
        try std.testing.expectEqualStrings("", parts[0].object.get("text").?.string);
        try std.testing.expectEqualStrings("", parts[2].object.get("text").?.string);
        try std.testing.expectEqualStrings("input_image", parts[3].object.get("type").?.string);
        try std.testing.expectEqualStrings("data:image/png;base64," ++ additive_base64, parts[3].object.get("image_url").?.string);
        try std.testing.expectEqualStrings("auto", parts[3].object.get("detail").?.string);
        const tool = history[3].object;
        try std.testing.expectEqualStrings("function_call_output", tool.get("type").?.string);
        try std.testing.expectEqualStrings("screenshot-call", tool.get("call_id").?.string);
        const observed = tool.get("output").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), observed.len);
        try std.testing.expectEqualStrings("input_text", observed[0].object.get("type").?.string);
        try std.testing.expectEqualStrings("Observed browser screenshot", observed[0].object.get("text").?.string);
        try std.testing.expectEqualStrings("input_image", observed[1].object.get("type").?.string);
        try std.testing.expectEqualStrings("data:image/png;base64," ++ additive_base64, observed[1].object.get("image_url").?.string);
        try std.testing.expectEqualStrings("auto", observed[1].object.get("detail").?.string);
        try std.testing.expectEqualStrings("", observed[2].object.get("text").?.string);
        try std.testing.expectEqualStrings("text-call", history[5].object.get("call_id").?.string);
        try std.testing.expectEqualStrings("Fresh text-only observation remains a string", history[5].object.get("output").?.string);
        for (0..additive_image_history.len + 1) |cut| {
            if (cut != 0) {
                const kind: codec_abi.ItemKind = additive_image_history[cut - 1].item;
                if (!kind.endsElement()) continue;
            }
            var resumed_buffer: [8192]u8 = undefined;
            var resumed: std.Io.Writer = .fixed(&resumed_buffer);
            try additiveImageStart(codec, &encoder, &carry, &resumed);
            try encodeForTesting(&encoder, &carry, additive_image_history[0..cut], &resumed);
            encoder = codecs.resumeFrom(codecs.initialCarry(codec, .low));
            try encodeForTesting(&encoder, &carry, additive_image_history[cut..], &resumed);
            try encodeForTesting(&encoder, &carry, &additive_image_tail, &resumed);
            try std.testing.expectEqualStrings(out.buffered(), resumed.buffered());
        }
        var prefix_buffer: [1024]u8 = undefined;
        var prefix: std.Io.Writer = .fixed(&prefix_buffer);
        try additiveImageStart(codec, &encoder, &carry, &prefix);
        try encodeForTesting(&encoder, &carry, additive_image_history[0..1], &prefix);
        try std.testing.expectStringStartsWith(out.buffered(), prefix.buffered());
    }
}

test "additive typed image pieces stay bounded over the new value domain" {
    for (std.enums.values(responses.Version)) |version| {
        for ([_]bool{ false, true }) |comma| {
            for (std.enums.values(codec_abi.ImageMime)) |mime| {
                for ([_]codec_abi.Item{
                    .{ .image_message_open = .user },
                    .{ .image_message_open = .instruction },
                    .image_tool_open,
                    .input_text,
                    .{ .input_image = mime },
                    .image_message_close,
                    .image_tool_close,
                }) |item| {
                    var encoder: responses.Encoder = .{ .carry = .{ .version = version, .input = .{ .state = if (comma) .comma else .first } }, .input_part_comma = comma };
                    var pieces: codec_abi.Pieces = .{ .len = 0 };
                    const header: codec_abi.ItemHeader = .{ .item = item, .handles = 0b1 };
                    try encoder.encodeItem(&header, &pieces);
                    try std.testing.expect(pieces.len <= codec_abi.max_pieces);
                    for (pieces.slice()) |piece| switch (piece) {
                        .literal => |bytes| try std.testing.expect(bytes.len != 0),
                        .content => |content| try std.testing.expect(header.has(content.handle)),
                        .object, .base64 => |handle| try std.testing.expect(header.has(handle)),
                    };
                }
            }
        }
    }
}

fn fragmentCarry(codec: Codec) Carry {
    return switch (codecs.initialCarry(codec, null)) {
        inline else => |initial, tag| reader: {
            if (comptime tag == .@"anthropic-messages/1" or tag == .@"openai-chat-completions/1") unreachable;
            break :reader @unionInit(Carry, @tagName(tag), .{ .version = initial.version, .input = .{ .state = .first } });
        },
    };
}

test "additive image-only and repeated parts keep MIME framing and order" {
    const expected_png = "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64," ++ additive_base64 ++ "\",\"detail\":\"auto\"}";
    const expected_jpeg = "{\"type\":\"input_image\",\"image_url\":\"data:image/jpeg;base64,/9j/2Q==\",\"detail\":\"auto\"}";
    for ([_]Codec{ .@"openai-responses/1", .@"openai-responses/2", .@"openai-responses/3" }) |codec| {
        for (std.enums.values(codec_abi.Author)) |author| {
            var buffer: [2048]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            var carry = fragmentCarry(codec);
            var encoder = codecs.resumeFrom(carry);
            try encodeForTesting(&encoder, &carry, &.{
                .{ .item = .{ .image_message_open = author } },
                .{ .item = .{ .input_image = .png }, .handles = &.{additive_png} },
                .{ .item = .image_message_close },
            }, &out);
            try std.testing.expectEqualStrings(if (author == .user) "{\"role\":\"user\",\"content\":[" ++ expected_png ++ "]}" else "{\"role\":\"developer\",\"content\":[" ++ expected_png ++ "]}", out.buffered());
            out.end = 0;
            carry = fragmentCarry(codec);
            encoder = codecs.resumeFrom(carry);
            try encodeForTesting(&encoder, &carry, &.{
                .{ .item = .image_tool_open, .handles = &.{"call\"\n"} },
                .{ .item = .{ .input_image = .png }, .handles = &.{additive_png} },
                .{ .item = .input_text, .handles = &.{"between"} },
                .{ .item = .{ .input_image = .jpeg }, .handles = &.{"\xff\xd8\xff\xd9"} },
                .{ .item = .{ .input_image = .png }, .handles = &.{additive_png} },
                .{ .item = .image_tool_close },
            }, &out);
            try std.testing.expectEqualStrings("{\"type\":\"function_call_output\",\"call_id\":\"call\\\"\\n\",\"output\":[" ++ expected_png ++ ",{\"type\":\"input_text\",\"text\":\"between\"}," ++ expected_jpeg ++ "," ++ expected_png ++ "]}", out.buffered());
        }
    }
}

test "a text part alone in a Message and in a Tool Result makes a JSON request on every codec" {
    for (std.enums.values(Codec)) |codec| {
        const effort: codec_abi.Effort = if (codec.clientClock()) .persistent else .low;
        var carry = codecs.initialCarry(codec, effort);
        var encoder = codecs.resumeFrom(carry);
        var buffer: [2048]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try encodeForTesting(&encoder, &carry, &.{
            .{ .item = .{ .settings = .{ .effort = effort, .starting_effort = effort, .session_affinity = @splat(0), .output_limit = 64, .model_length = 1 } }, .handles = &.{"m"} },
            .{ .item = .{ .message = .instruction }, .handles = &.{"i"} },
            .{ .item = .history_start },
            .{ .item = .{ .image_message_open = .user } },
            .{ .item = .input_text, .handles = &.{"only message part"} },
            .{ .item = .image_message_close },
            .{ .item = .{ .output_open = .{ .kind = .function_call, .phase = .unphased, .omit_reasoning_text = false } }, .handles = &.{ "browser", "call", "{}" } },
            .{ .item = .output_close },
            .{ .item = .image_tool_open, .handles = &.{"call"} },
            .{ .item = .input_text, .handles = &.{"only result part"} },
            .{ .item = .image_tool_close },
            .{ .item = .history_end },
            .{ .item = .{ .operation = effort } },
            .{ .item = .tools_start },
        }, &out);
        if (codec.clientClock()) try encodeForTesting(&encoder, &carry, &.{
            .{ .item = .required_read, .handles = &.{ "curr_time", "UTC time", "{}" } },
        }, &out);
        try encodeForTesting(&encoder, &carry, &.{
            .{ .item = .text_format },
            .{ .item = .request_end },
        }, &out);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.buffered(), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), "only message part\"}]"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), "only result part\"}]"));
    }
}

test "a summary request asks for the summary after the history and forbids calls on every codec" {
    for (std.enums.values(Codec)) |codec| {
        const effort: codec_abi.Effort = if (codec.clientClock()) .persistent else .low;
        var carry = codecs.initialCarry(codec, effort);
        var encoder = codecs.resumeFrom(carry);
        var buffer: [2048]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        try encodeForTesting(&encoder, &carry, &.{
            .{ .item = .{ .settings = .{ .effort = effort, .starting_effort = effort, .session_affinity = @splat(0), .output_limit = 64, .model_length = 1 } }, .handles = &.{"m"} },
            .{ .item = .{ .message = .instruction }, .handles = &.{"i"} },
            .{ .item = .history_start },
            .{ .item = .{ .message = .user }, .handles = &.{"one"} },
            .{ .item = .{ .output_open = .{ .kind = .message, .phase = .unphased, .omit_reasoning_text = false } } },
            .{ .item = .{ .output_part = .{ .array = .content, .kind = .output_text } }, .handles = &.{"done"} },
            .{ .item = .output_close },
            .{ .item = .history_end },
            .{ .item = .{ .operation = effort } },
            .{ .item = .summary_request, .handles = &.{"keep \"the\" ledger"} },
            .{ .item = .tools_start },
        }, &out);
        if (codec.clientClock()) try encodeForTesting(&encoder, &carry, &.{
            .{ .item = .required_read, .handles = &.{ "curr_time", "UTC time", "{}" } },
        }, &out);
        try encodeForTesting(&encoder, &carry, &.{
            .{ .item = .text_format },
            .{ .item = .request_end },
        }, &out);
        const bytes = out.buffered();
        const summary = if (codec == .@"open-responses/1")
            "\"done\"}]},{\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":\"keep \\\"the\\\" ledger\"},{\"type\":\"input_text\",\"text\":\"Write the summary as text. Do not call any tool.\"}]}]"
        else switch (codecs.dialect(codec)) {
            .openai_responses, .client_clock => "\"done\"}]},{\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":\"keep \\\"the\\\" ledger\"}]}]",
            .anthropic_messages, .openai_chat_completions => "\"done\"}]},{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"keep \\\"the\\\" ledger\"},{\"type\":\"text\",\"text\":\"Write the summary as text. Do not call any tool.\"}]}]",
        };
        try std.testing.expect(std.mem.indexOf(u8, bytes, summary) != null);
        if (codecs.summarizes(codec)) {
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, bytes, "tool_choice"));
        } else {
            try std.testing.expectStringEndsWith(bytes, ",\"tool_choice\":\"none\"}");
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "tool_choice"));
        }
        if (codec == .@"open-responses/1") try std.testing.expectStringEndsWith(bytes, "],\"tools\":[],\"text\":{\"verbosity\":\"low\"}}");
        try std.testing.expect(std.mem.indexOf(u8, bytes, "context_management") == null);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "compaction") == null);
    }
}

test "still image formats use the original MIME and base64 on each model wire" {
    const media = @import("input_media.zig");
    for (std.enums.values(Codec)) |codec| {
        const dialect = codecs.dialect(codec);
        inline for (.{ .{ "gif", media.gif_fixture }, .{ "webp", media.webp_fixture } }) |row| {
            const mime = @field(codec_abi.ImageMime, row[0]);
            var buffer: [1024]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            var encoder = codecs.resumeFrom(codecs.initialCarry(codec, null));
            try encodeForTesting(&encoder, null, &.{
                .{ .item = .{ .image_message_open = .user } },
                .{ .item = .{ .input_image = mime }, .handles = &.{row[1]} },
                .{ .item = .image_message_close },
            }, &out);
            const data = media.fixtureBase64(row[1]);
            const expected: []const u8 = if (dialect == .anthropic_messages) "\"media_type\":\"image/" ++ row[0] ++ "\",\"data\":\"" ++ data ++ "\"" else "data:image/" ++ row[0] ++ ";base64," ++ data ++ "\"";
            try std.testing.expect(std.mem.indexOf(u8, out.buffered(), expected) != null);
        }
    }
}
