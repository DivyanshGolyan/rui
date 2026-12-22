const std = @import("std");
const connection_name = @import("connection.zig");
const codec_abi = @import("codec_abi.zig");
const output_item = @import("output_item.zig");

pub const Dialect = codec_abi.Dialect;

pub const Wire = struct {
    connection: connection_name.Name,
    dialect: Dialect,

    pub fn eql(self: Wire, other: Wire) bool {
        return self.dialect == other.dialect and self.connection.eql(other.connection);
    }
};

pub const Binding = struct {
    wire: Wire,
    model: []const u8,

    pub fn eql(self: Binding, other: Binding) bool {
        return self.wire.eql(other.wire) and std.mem.eql(u8, self.model, other.model);
    }

    pub fn digest(self: Binding) [32]u8 {
        var hasher: std.crypto.hash.sha2.Sha256 = .init(.{});
        for ([_][]const u8{ self.wire.connection.slice(), @tagName(self.wire.dialect), self.model }) |part| {
            var length: [8]u8 = undefined;
            std.mem.writeInt(u64, &length, part.len, .little);
            hasher.update(&length);
            hasher.update(part);
        }
        return hasher.finalResult();
    }
};

pub const Use = output_item.Use;
pub const Kind = output_item.Kind;

pub const Replay = enum {
    omit,
    neutral,
    exact,
};

pub fn decide(kind: Kind, producer: Binding, request: Binding, use: Use) Replay {
    const same_wire = producer.wire.eql(request.wire);
    const same_binding = same_wire and std.mem.eql(u8, producer.model, request.model);
    return switch (kind) {
        .reasoning, .reasoning_deadline, .current_time_reminder, .clock_call, .clock_call_output, .configuration_update => if (same_binding) .exact else .omit,
        .compaction => if (use == .selected_base and same_binding) .exact else .omit,
        .message, .function_call => if (same_wire) .exact else .neutral,
        .web_search_call => if (same_wire) .exact else .omit,
    };
}

test "decide over kind x producing relation x use" {
    const producer = binding("marlin", .openai_responses, "model-a");
    const relations = [_]struct { name: []const u8, request: Binding }{
        .{ .name = "same binding", .request = binding("marlin", .openai_responses, "model-a") },
        .{ .name = "same wire, other model", .request = binding("marlin", .openai_responses, "model-b") },
        .{ .name = "other connection", .request = binding("chatgpt", .openai_responses, "model-a") },
        .{ .name = "other dialect", .request = binding("marlin", .anthropic_messages, "model-a") },
    };
    const Expect = struct { kind: Kind, use: Use, relation: usize, replay: Replay };
    const expected = [_]Expect{
        .{ .kind = .message, .use = .history, .relation = 0, .replay = .exact },
        .{ .kind = .message, .use = .history, .relation = 1, .replay = .exact },
        .{ .kind = .message, .use = .history, .relation = 2, .replay = .neutral },
        .{ .kind = .message, .use = .history, .relation = 3, .replay = .neutral },
        .{ .kind = .message, .use = .selected_base, .relation = 0, .replay = .exact },
        .{ .kind = .message, .use = .selected_base, .relation = 1, .replay = .exact },
        .{ .kind = .message, .use = .selected_base, .relation = 2, .replay = .neutral },
        .{ .kind = .message, .use = .selected_base, .relation = 3, .replay = .neutral },
        .{ .kind = .function_call, .use = .history, .relation = 0, .replay = .exact },
        .{ .kind = .function_call, .use = .history, .relation = 1, .replay = .exact },
        .{ .kind = .function_call, .use = .history, .relation = 2, .replay = .neutral },
        .{ .kind = .function_call, .use = .history, .relation = 3, .replay = .neutral },
        .{ .kind = .function_call, .use = .selected_base, .relation = 0, .replay = .exact },
        .{ .kind = .function_call, .use = .selected_base, .relation = 1, .replay = .exact },
        .{ .kind = .function_call, .use = .selected_base, .relation = 2, .replay = .neutral },
        .{ .kind = .function_call, .use = .selected_base, .relation = 3, .replay = .neutral },
        .{ .kind = .web_search_call, .use = .history, .relation = 0, .replay = .exact },
        .{ .kind = .web_search_call, .use = .history, .relation = 1, .replay = .exact },
        .{ .kind = .web_search_call, .use = .history, .relation = 2, .replay = .omit },
        .{ .kind = .web_search_call, .use = .history, .relation = 3, .replay = .omit },
        .{ .kind = .web_search_call, .use = .selected_base, .relation = 0, .replay = .exact },
        .{ .kind = .web_search_call, .use = .selected_base, .relation = 1, .replay = .exact },
        .{ .kind = .web_search_call, .use = .selected_base, .relation = 2, .replay = .omit },
        .{ .kind = .web_search_call, .use = .selected_base, .relation = 3, .replay = .omit },
        .{ .kind = .reasoning, .use = .history, .relation = 0, .replay = .exact },
        .{ .kind = .reasoning, .use = .history, .relation = 1, .replay = .omit },
        .{ .kind = .reasoning, .use = .history, .relation = 2, .replay = .omit },
        .{ .kind = .reasoning, .use = .history, .relation = 3, .replay = .omit },
        .{ .kind = .reasoning, .use = .selected_base, .relation = 0, .replay = .exact },
        .{ .kind = .reasoning, .use = .selected_base, .relation = 1, .replay = .omit },
        .{ .kind = .reasoning, .use = .selected_base, .relation = 2, .replay = .omit },
        .{ .kind = .reasoning, .use = .selected_base, .relation = 3, .replay = .omit },
        .{ .kind = .compaction, .use = .history, .relation = 0, .replay = .omit },
        .{ .kind = .compaction, .use = .history, .relation = 1, .replay = .omit },
        .{ .kind = .compaction, .use = .history, .relation = 2, .replay = .omit },
        .{ .kind = .compaction, .use = .history, .relation = 3, .replay = .omit },
        .{ .kind = .compaction, .use = .selected_base, .relation = 0, .replay = .exact },
        .{ .kind = .compaction, .use = .selected_base, .relation = 1, .replay = .omit },
        .{ .kind = .compaction, .use = .selected_base, .relation = 2, .replay = .omit },
        .{ .kind = .compaction, .use = .selected_base, .relation = 3, .replay = .omit },
        .{ .kind = .reasoning_deadline, .use = .history, .relation = 0, .replay = .exact },
        .{ .kind = .reasoning_deadline, .use = .history, .relation = 1, .replay = .omit },
        .{ .kind = .reasoning_deadline, .use = .history, .relation = 2, .replay = .omit },
        .{ .kind = .reasoning_deadline, .use = .history, .relation = 3, .replay = .omit },
        .{ .kind = .reasoning_deadline, .use = .selected_base, .relation = 0, .replay = .exact },
        .{ .kind = .reasoning_deadline, .use = .selected_base, .relation = 1, .replay = .omit },
        .{ .kind = .reasoning_deadline, .use = .selected_base, .relation = 2, .replay = .omit },
        .{ .kind = .reasoning_deadline, .use = .selected_base, .relation = 3, .replay = .omit },
        .{ .kind = .current_time_reminder, .use = .history, .relation = 0, .replay = .exact },
        .{ .kind = .current_time_reminder, .use = .history, .relation = 1, .replay = .omit },
        .{ .kind = .current_time_reminder, .use = .history, .relation = 2, .replay = .omit },
        .{ .kind = .current_time_reminder, .use = .history, .relation = 3, .replay = .omit },
        .{ .kind = .current_time_reminder, .use = .selected_base, .relation = 0, .replay = .exact },
        .{ .kind = .current_time_reminder, .use = .selected_base, .relation = 1, .replay = .omit },
        .{ .kind = .current_time_reminder, .use = .selected_base, .relation = 2, .replay = .omit },
        .{ .kind = .current_time_reminder, .use = .selected_base, .relation = 3, .replay = .omit },
        .{ .kind = .clock_call, .use = .history, .relation = 0, .replay = .exact },
        .{ .kind = .clock_call, .use = .history, .relation = 1, .replay = .omit },
        .{ .kind = .clock_call, .use = .history, .relation = 2, .replay = .omit },
        .{ .kind = .clock_call, .use = .history, .relation = 3, .replay = .omit },
        .{ .kind = .clock_call, .use = .selected_base, .relation = 0, .replay = .exact },
        .{ .kind = .clock_call, .use = .selected_base, .relation = 1, .replay = .omit },
        .{ .kind = .clock_call, .use = .selected_base, .relation = 2, .replay = .omit },
        .{ .kind = .clock_call, .use = .selected_base, .relation = 3, .replay = .omit },
        .{ .kind = .clock_call_output, .use = .history, .relation = 0, .replay = .exact },
        .{ .kind = .clock_call_output, .use = .history, .relation = 1, .replay = .omit },
        .{ .kind = .clock_call_output, .use = .history, .relation = 2, .replay = .omit },
        .{ .kind = .clock_call_output, .use = .history, .relation = 3, .replay = .omit },
        .{ .kind = .clock_call_output, .use = .selected_base, .relation = 0, .replay = .exact },
        .{ .kind = .clock_call_output, .use = .selected_base, .relation = 1, .replay = .omit },
        .{ .kind = .clock_call_output, .use = .selected_base, .relation = 2, .replay = .omit },
        .{ .kind = .clock_call_output, .use = .selected_base, .relation = 3, .replay = .omit },
        .{ .kind = .configuration_update, .use = .history, .relation = 0, .replay = .exact },
        .{ .kind = .configuration_update, .use = .history, .relation = 1, .replay = .omit },
        .{ .kind = .configuration_update, .use = .history, .relation = 2, .replay = .omit },
        .{ .kind = .configuration_update, .use = .history, .relation = 3, .replay = .omit },
        .{ .kind = .configuration_update, .use = .selected_base, .relation = 0, .replay = .exact },
        .{ .kind = .configuration_update, .use = .selected_base, .relation = 1, .replay = .omit },
        .{ .kind = .configuration_update, .use = .selected_base, .relation = 2, .replay = .omit },
        .{ .kind = .configuration_update, .use = .selected_base, .relation = 3, .replay = .omit },
    };
    try std.testing.expectEqual(std.meta.tags(Kind).len * 2 * relations.len, expected.len);
    for (expected) |cell| {
        errdefer std.debug.print("{s} {s} {s}\n", .{ @tagName(cell.kind), @tagName(cell.use), relations[cell.relation].name });
        try std.testing.expectEqual(cell.replay, decide(cell.kind, producer, relations[cell.relation].request, cell.use));
    }
    inline for (std.meta.tags(Kind)) |kind| for (std.meta.tags(Use)) |use| for (relations) |relation| {
        const replay = decide(kind, producer, relation.request, use);
        if (replay == .exact) try std.testing.expect(producer.wire.eql(relation.request.wire));
        if (kind != .message and kind != .function_call) try std.testing.expect(replay != .neutral);
    };
}

test "a Binding is equal, and digests alike, only on the whole of its wire and model" {
    const base = binding("marlin", .openai_responses, "model-a");
    try std.testing.expect(base.eql(binding("marlin", .openai_responses, "model-a")));
    try std.testing.expectEqual(base.digest(), binding("marlin", .openai_responses, "model-a").digest());
    for ([_]Binding{
        binding("marlin", .openai_responses, "model-b"),
        binding("chatgpt", .openai_responses, "model-a"),
        binding("marlin", .anthropic_messages, "model-a"),
        binding("marlin", .openai_responses, "model-a-"),
    }) |other| {
        try std.testing.expect(!base.eql(other));
        try std.testing.expect(!std.mem.eql(u8, &base.digest(), &other.digest()));
    }
}

fn binding(text: []const u8, dialect: Dialect, model: []const u8) Binding {
    return .{ .wire = .{ .connection = connection_name.Name.parse(text).?, .dialect = dialect }, .model = model };
}
