const std = @import("std");
const codec_abi = @import("codec_abi.zig");
const turn_policy = @import("turn_policy.zig");

pub const Facts = struct {
    purpose: turn_policy.Purpose,
    items: u64,
    finals: u64,
    answered: bool,
    calls: u64,
    compacted: bool,
    check: ?codec_abi.Reason,
};

pub fn admit(facts: Facts) anyerror!void {
    if (facts.items == 0) return error.MissingProviderOutputItems;
    if (facts.finals > 1) return error.MultipleFinalAnswers;
    switch (facts.purpose) {
        .assistant_response => if (!facts.answered and facts.calls == 0) return error.MissingAssistantAnswer,
        .compaction => if (!facts.compacted) return error.MissingCompactionItem,
    }
    if (facts.check) |reason| return codec_abi.reasonError(reason);
}

test "a completed response is admitted only with items, at most one final, what its purpose needs, and a clean check" {
    const answer: Facts = .{ .purpose = .assistant_response, .items = 1, .finals = 0, .answered = true, .calls = 0, .compacted = false, .check = null };
    const compaction: Facts = .{ .purpose = .compaction, .items = 1, .finals = 0, .answered = false, .calls = 0, .compacted = true, .check = null };
    const Row = struct { facts: Facts, refusal: ?anyerror };
    const rows = [_]Row{
        .{ .facts = answer, .refusal = null },
        .{ .facts = .{ .purpose = .assistant_response, .items = 2, .finals = 1, .answered = true, .calls = 0, .compacted = false, .check = null }, .refusal = null },
        .{ .facts = .{ .purpose = .assistant_response, .items = 1, .finals = 0, .answered = false, .calls = 1, .compacted = false, .check = null }, .refusal = null },
        .{ .facts = .{ .purpose = .assistant_response, .items = 3, .finals = 0, .answered = true, .calls = 2, .compacted = true, .check = null }, .refusal = null },
        .{ .facts = compaction, .refusal = null },
        .{ .facts = .{ .purpose = .compaction, .items = 2, .finals = 1, .answered = true, .calls = 0, .compacted = true, .check = null }, .refusal = null },
        .{ .facts = .{ .purpose = .assistant_response, .items = 0, .finals = 0, .answered = true, .calls = 0, .compacted = false, .check = null }, .refusal = error.MissingProviderOutputItems },
        .{ .facts = .{ .purpose = .compaction, .items = 0, .finals = 2, .answered = false, .calls = 0, .compacted = false, .check = .incomplete_provider_output }, .refusal = error.MissingProviderOutputItems },
        .{ .facts = .{ .purpose = .assistant_response, .items = 2, .finals = 2, .answered = true, .calls = 0, .compacted = false, .check = null }, .refusal = error.MultipleFinalAnswers },
        .{ .facts = .{ .purpose = .assistant_response, .items = 2, .finals = 2, .answered = false, .calls = 0, .compacted = false, .check = .incomplete_provider_output }, .refusal = error.MultipleFinalAnswers },
        .{ .facts = .{ .purpose = .compaction, .items = 3, .finals = 3, .answered = true, .calls = 0, .compacted = false, .check = null }, .refusal = error.MultipleFinalAnswers },
        .{ .facts = .{ .purpose = .assistant_response, .items = 1, .finals = 0, .answered = false, .calls = 0, .compacted = false, .check = null }, .refusal = error.MissingAssistantAnswer },
        .{ .facts = .{ .purpose = .assistant_response, .items = 1, .finals = 0, .answered = false, .calls = 0, .compacted = true, .check = .incomplete_provider_output }, .refusal = error.MissingAssistantAnswer },
        .{ .facts = .{ .purpose = .compaction, .items = 1, .finals = 0, .answered = true, .calls = 1, .compacted = false, .check = null }, .refusal = error.MissingCompactionItem },
        .{ .facts = .{ .purpose = .compaction, .items = 1, .finals = 0, .answered = false, .calls = 0, .compacted = false, .check = .incomplete_provider_output }, .refusal = error.MissingCompactionItem },
        .{ .facts = .{ .purpose = .assistant_response, .items = 1, .finals = 1, .answered = true, .calls = 0, .compacted = false, .check = .incomplete_provider_output }, .refusal = error.IncompleteProviderOutput },
        .{ .facts = .{ .purpose = .assistant_response, .items = 1, .finals = 0, .answered = false, .calls = 1, .compacted = false, .check = .contradictory_provider_output }, .refusal = error.ContradictoryProviderOutput },
        .{ .facts = .{ .purpose = .compaction, .items = 1, .finals = 0, .answered = false, .calls = 0, .compacted = true, .check = .missing_provider_field }, .refusal = error.MissingProviderField },
    };
    for (rows, 0..) |row, at| {
        errdefer std.debug.print("row {d}\n", .{at});
        if (row.refusal) |refusal| {
            try std.testing.expectError(refusal, admit(row.facts));
        } else try admit(row.facts);
    }
}

test "every codec reason names the error of the same words" {
    try std.testing.expectEqual(error.ContradictoryProviderOutput, codec_abi.reasonError(.contradictory_provider_output));
    try std.testing.expectEqual(error.JsonTooDeep, codec_abi.reasonError(.json_too_deep));
    try std.testing.expectEqual(error.UnsupportedMessagePhase, codec_abi.reasonError(.unsupported_message_phase));
}
