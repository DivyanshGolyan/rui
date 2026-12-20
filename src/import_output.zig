const std = @import("std");
const Codec = @import("provider_name.zig").Codec;
const codecs = @import("codecs.zig");
const import_transcript = @import("import_transcript.zig");

pub const Framed = struct {
    bytes: []const u8,
    dropped_reasoning: u64,
};

pub fn frame(arena: std.mem.Allocator, codec: Codec, session_model: []const u8, assistant: *const import_transcript.Assistant) error{OutOfMemory}!Framed {
    const reasoning = count(assistant.replies);
    if (reasoning != 0 and keepsReasoning(codec, session_model, assistant)) {
        var kept: std.Io.Writer.Allocating = .init(arena);
        if (codecs.frameImport(codec, arena, &kept.writer, assistant.model, assistant.replies)) {
            return .{ .bytes = kept.written(), .dropped_reasoning = 0 };
        } else |err| switch (err) {
            error.ForeignReasoning => {},
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        }
    }
    const replies = try arena.alloc(import_transcript.Reply, assistant.replies.len - reasoning);
    var at: usize = 0;
    for (assistant.replies) |reply| if (reply != .reasoning) {
        replies[at] = reply;
        at += 1;
    };
    var dropped: std.Io.Writer.Allocating = .init(arena);
    codecs.frameImport(codec, arena, &dropped.writer, assistant.model, replies) catch |err| switch (err) {
        error.ForeignReasoning => unreachable,
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return .{ .bytes = dropped.written(), .dropped_reasoning = reasoning };
}

pub fn frameSummary(arena: std.mem.Allocator, codec: Codec, session_model: []const u8, summary: []const u8) error{OutOfMemory}!Framed {
    return frame(arena, codec, session_model, &.{
        .dialect = @tagName(codecs.dialect(codec)),
        .model = session_model,
        .replies = &.{.{ .text = summary }},
    });
}

fn keepsReasoning(codec: Codec, session_model: []const u8, assistant: *const import_transcript.Assistant) bool {
    return std.mem.eql(u8, assistant.dialect, @tagName(codecs.dialect(codec))) and std.mem.eql(u8, assistant.model, session_model);
}

fn count(replies: []const import_transcript.Reply) u64 {
    var reasoning: u64 = 0;
    for (replies) |reply| reasoning += @intFromBool(reply == .reasoning);
    return reasoning;
}

const Decoded = struct {
    items: u64,
    calls: u64,
    answer: [32]u8,
    fields: [4][32]u8 = undefined,
    field_count: usize = 0,
};

fn decodeForTest(codec: Codec, bytes: []const u8) !Decoded {
    const output_decode = @import("output_decode.zig");
    const output_format = @import("output_format.zig");
    const protocol = @import("protocol.zig");
    const named_scratch = @import("named_scratch.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [protocol.max_store_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(std.testing.io, &root);
    var used: std.atomic.Value(u64) = .init(0);
    var retained: ?named_scratch.Owner = null;
    var metadata = try output_format.OutputMetadataWriter.init(std.testing.io, root[0..root_length], "metadata", .{ .used = &used, .limit = 1 << 20 }, .{}, &retained);
    defer metadata.deinit();
    const file = try tmp.dir.createFile(std.testing.io, "response", .{ .read = true });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, bytes);
    var data_used: std.atomic.Value(u64) = .init(0);
    var event_data: output_decode.EventData = undefined;
    try event_data.init(std.testing.io, root[0..root_length], "event-data", .{ .used = &data_used, .limit = bytes.len }, false, &retained);
    defer event_data.deinit();
    var interpreted: output_decode.Interpretation = undefined;
    output_decode.interpret(output_decode.testingInterpret(), codec, std.testing.io, file, bytes.len, &metadata, &event_data, .assistant_response, .{}, output_decode.testingProviderFailure(), &interpreted);
    const accepted = switch (interpreted) {
        .accepted => |value| value,
        .rejected => |rejected| {
            std.debug.print("rejected {s}: {t}\n", .{ rejected.code, rejected.reason });
            return error.TestUnexpectedResult;
        },
    };
    var decoded: Decoded = .{ .items = accepted.output.item_count, .calls = accepted.output.call_count, .answer = accepted.output.answer_digest };
    try metadata.sealForRead();
    var reader = try output_format.OutputMetadataReader.init(std.testing.io, metadata.file);
    while (try reader.next()) |record| switch (record.tag) {
        .name, .call_id, .arguments => {
            decoded.fields[decoded.field_count] = record.content_digest;
            decoded.field_count += 1;
        },
        else => {},
    };
    return decoded;
}

const digest = @import("content_string.zig").digest;

test "an imported assistant item decodes through each codec as the answer and calls it holds" {
    const answer = "Done: \"quoted\", a tab\there, a line\nand λ.";
    const call: import_transcript.Reply = .{ .call = .{ .call_id = "call_1", .name = "read_file", .arguments = "{\"path\":\"a \\\"b\\\".txt\"}", .outcome = .succeeded, .parts = &.{} } };
    const cases = [_]struct { codec: Codec, bag: []const u8 }{
        .{ .codec = .@"openai-responses/1", .bag = "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"opaque\"}" },
        .{ .codec = .@"openai-responses/3", .bag = "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"opaque\"}" },
        .{ .codec = .@"anthropic-messages/1", .bag = "{\"type\":\"thinking\",\"thinking\":\"first \\\"plan\\\"\",\"signature\":\"sig\"}" },
        .{ .codec = .@"anthropic-messages/1", .bag = "{\"type\":\"redacted_thinking\",\"data\":\"sealed\"}" },
    };
    for (cases) |case| {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const dialect = @tagName(codecs.dialect(case.codec));
        const with_call: import_transcript.Assistant = .{ .dialect = dialect, .model = "model-a", .replies = &.{ .{ .reasoning = case.bag }, .{ .text = "Reading it." }, call } };
        const framed = try frame(arena, case.codec, "model-a", &with_call);
        try std.testing.expectEqual(@as(u64, 0), framed.dropped_reasoning);
        const decoded = try decodeForTest(case.codec, framed.bytes);
        try std.testing.expectEqual(@as(u64, 3), decoded.items);
        try std.testing.expectEqual(@as(u64, 1), decoded.calls);
        try std.testing.expectEqual(@as(usize, 3), decoded.field_count);
        try std.testing.expectEqualSlices(u8, &digest("read_file"), &decoded.fields[0]);
        try std.testing.expectEqualSlices(u8, &digest("call_1"), &decoded.fields[1]);
        try std.testing.expectEqualSlices(u8, &digest(call.call.arguments), &decoded.fields[2]);

        const answered: import_transcript.Assistant = .{ .dialect = dialect, .model = "model-a", .replies = &.{.{ .text = answer }} };
        const final = try decodeForTest(case.codec, (try frame(arena, case.codec, "model-a", &answered)).bytes);
        try std.testing.expectEqual(@as(u64, 1), final.items);
        try std.testing.expectEqual(@as(u64, 0), final.calls);
        try std.testing.expectEqualSlices(u8, &digest(answer), &final.answer);
    }
}

test "imported Responses calls round trip ordinary and clock names in the saved protocol" {
    for ([_]Codec{ .@"openai-responses/1", .@"openai-responses/2", .@"openai-responses/3", .@"open-responses/1", .@"openai-client-clock/1", .@"openai-plan-clock/1" }) |codec| {
        for ([_][]const u8{ "read_file", "curr_time" }) |name| {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const framed = try frame(arena.allocator(), codec, "model-a", &.{
                .dialect = @tagName(codecs.dialect(codec)),
                .model = "model-a",
                .replies = &.{.{ .call = .{ .call_id = "call_1", .name = name, .arguments = "{}", .outcome = .succeeded, .parts = &.{} } }},
            });
            const decoded = try decodeForTest(codec, framed.bytes);
            try std.testing.expectEqual(@as(u64, 1), decoded.calls);
            try std.testing.expectEqual(@as(usize, 3), decoded.field_count);
            try std.testing.expectEqual(digest(name), decoded.fields[0]);
        }
    }
}

test "an imported item keeps its reasoning only for the provider and model that wrote it" {
    const responses_bag = "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"opaque\"}";
    const cases = [_]struct { codec: Codec, dialect: []const u8, model: []const u8, bag: []const u8, dropped: u64 }{
        .{ .codec = .@"openai-responses/1", .dialect = "openai_responses", .model = "model-a", .bag = responses_bag, .dropped = 0 },
        .{ .codec = .@"openai-responses/1", .dialect = "openai_responses", .model = "model-b", .bag = responses_bag, .dropped = 1 },
        .{ .codec = .@"openai-responses/1", .dialect = "anthropic_messages", .model = "model-a", .bag = responses_bag, .dropped = 1 },
        .{ .codec = .@"anthropic-messages/1", .dialect = "openai_responses", .model = "model-a", .bag = responses_bag, .dropped = 1 },
        .{ .codec = .@"openai-responses/1", .dialect = "openai_responses", .model = "model-a", .bag = "{\"type\":\"reasoning\",\n\n\"id\":\"rs_1\",\r\n\"summary\":[],\"encrypted_content\":\"opaque\"}", .dropped = 0 },
        .{ .codec = .@"anthropic-messages/1", .dialect = "anthropic_messages", .model = "model-a", .bag = "{\"type\":\"thinking\",\n\n\"thinking\":\"plan\",\r\n\"signature\":\"sig\"}", .dropped = 0 },
        .{ .codec = .@"anthropic-messages/1", .dialect = "anthropic_messages", .model = "model-a", .bag = "{\"type\":\"redacted_thinking\",\n\n\"data\":\"sealed\"}", .dropped = 0 },
        .{ .codec = .@"openai-responses/1", .dialect = "openai_responses", .model = "model-a", .bag = "{\"type\":\"reasoning\",\"type\":\"reasoning\"}", .dropped = 1 },
        .{ .codec = .@"anthropic-messages/1", .dialect = "anthropic_messages", .model = "model-a", .bag = "{\"type\":\"thinking\",\"thinking\":\"t\",\"signature\":7}", .dropped = 1 },
        .{ .codec = .@"openai-responses/1", .dialect = "openai_responses", .model = "model-a", .bag = "{\"type\":\"message\",\"id\":\"m\"}", .dropped = 1 },
        .{ .codec = .@"openai-responses/1", .dialect = "openai_responses", .model = "model-a", .bag = "not json", .dropped = 1 },
        .{ .codec = .@"anthropic-messages/1", .dialect = "anthropic_messages", .model = "model-a", .bag = "{\"type\":\"thinking\",\"thinking\":\"no signature\"}", .dropped = 1 },
        .{ .codec = .@"anthropic-messages/1", .dialect = "anthropic_messages", .model = "model-a", .bag = "{\"type\":\"reasoning\"}", .dropped = 1 },
    };
    for (cases) |case| {
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const assistant: import_transcript.Assistant = .{ .dialect = case.dialect, .model = case.model, .replies = &.{ .{ .reasoning = case.bag }, .{ .text = "ok" } } };
        const framed = try frame(arena_state.allocator(), case.codec, "model-a", &assistant);
        try std.testing.expectEqual(case.dropped, framed.dropped_reasoning);
        const decoded = try decodeForTest(case.codec, framed.bytes);
        try std.testing.expectEqual(2 - case.dropped, decoded.items);
        try std.testing.expectEqualSlices(u8, &digest("ok"), &decoded.answer);
    }
}

test "an imported Chat Completions reply drops its reasoning and decodes its text and call" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const codec: Codec = .@"openai-chat-completions/1";
    const call: import_transcript.Reply = .{ .call = .{ .call_id = "call_1", .name = "read_file", .arguments = "{\"path\":\"a\"}", .outcome = .succeeded, .parts = &.{} } };
    const assistant: import_transcript.Assistant = .{ .dialect = @tagName(codecs.dialect(codec)), .model = "model-a", .replies = &.{ .{ .reasoning = "{}" }, .{ .text = "Reading it." }, call } };
    const framed = try frame(arena_state.allocator(), codec, "model-a", &assistant);
    try std.testing.expectEqual(@as(u64, 1), framed.dropped_reasoning);
    const decoded = try decodeForTest(codec, framed.bytes);
    try std.testing.expectEqual(@as(u64, 2), decoded.items);
    try std.testing.expectEqual(@as(u64, 1), decoded.calls);
    try std.testing.expectEqualSlices(u8, &digest("read_file"), &decoded.fields[0]);
    try std.testing.expectEqualSlices(u8, &digest("call_1"), &decoded.fields[1]);
    try std.testing.expectEqualSlices(u8, &digest(call.call.arguments), &decoded.fields[2]);
}
