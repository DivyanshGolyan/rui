const std = @import("std");

pub const Purpose = enum { assistant_response, compaction };

pub const OutputFact = enum {
    answer,
    tool_proposals,
    compacted,
};

pub const Resolution = enum {
    answer,
    compacted,
    tool_proposals,
    interrupted,
    context_overflow,

    pub fn of(output: OutputFact) Resolution {
        return switch (output) {
            .answer => .answer,
            .tool_proposals => .tool_proposals,
            .compacted => .compacted,
        };
    }

    pub fn parse(code: []const u8) ?Resolution {
        return std.meta.stringToEnum(Resolution, code);
    }
};

pub const accepted = [_]Resolution{ .answer, .compacted, .tool_proposals };
pub const continues_with_input = [_]Resolution{ .answer, .compacted, .interrupted, .context_overflow };
pub const continues_without_input = [_]Resolution{ .answer, .compacted, .context_overflow };
comptime {
    for (continues_without_input) |resolution| {
        if (!contains(&continues_with_input, resolution))
            @compileError("a Turn that continues without input must also continue with it");
    }
}

pub fn contains(comptime set: []const Resolution, resolution: Resolution) bool {
    return std.mem.indexOfScalar(Resolution, set, resolution) != null;
}

pub fn outputFact(purpose: Purpose, calls: u64) OutputFact {
    return if (purpose == .compaction) .compacted else if (calls != 0) .tool_proposals else .answer;
}

/// Who writes a compaction: the provider's opaque compaction item, or the Host's summary request, whose accepted
/// output is an ordinary message.
pub const Writer = enum { provider, host };

/// What an Operation's accepted output must be.
pub const Candidate = enum {
    assistant_response,
    provider_compaction,
    host_summary,

    pub fn of(purpose: Purpose, writer: Writer) Candidate {
        return switch (purpose) {
            .assistant_response => .assistant_response,
            .compaction => switch (writer) {
                .provider => .provider_compaction,
                .host => .host_summary,
            },
        };
    }

    /// What settlement does with an output: keeps it, refuses it as contradictory, or asks again. A Host summary
    /// that calls a tool is asked again: an Open Responses request can only ask in words not to call one.
    pub const Verdict = enum { accepted, contradictory, ask_again };

    pub fn judge(candidate: Candidate, shape: OutputShape) Verdict {
        if (accepts(candidate, shape)) return .accepted;
        const acted = shape.calls != 0 or shape.web_searches != 0;
        const compacted = shape.compactions != 0 or shape.empty_compactions != 0;
        return if (candidate == .host_summary and acted and !compacted) .ask_again else .contradictory;
    }
};

/// The counts settlement reads from a candidate output's items and parts.
pub const OutputShape = struct {
    compactions: u64 = 0,
    empty_compactions: u64 = 0,
    calls: u64 = 0,
    web_searches: u64 = 0,
    messages: u64 = 0,
    message_text_bytes: u64 = 0,
    refusals: u64 = 0,
};

/// Whether `shape` is an acceptable output for `candidate`. A provider compaction is exactly one non-empty compaction
/// item and no Actions; a Host summary is exactly one message with text, no refusal, and nothing else that acts or
/// compacts; an assistant response carries no compaction item.
fn accepts(candidate: Candidate, shape: OutputShape) bool {
    if (shape.empty_compactions != 0) return false;
    return switch (candidate) {
        .assistant_response => shape.compactions == 0,
        .provider_compaction => shape.compactions == 1 and shape.calls == 0 and shape.web_searches == 0,
        .host_summary => shape.compactions == 0 and shape.calls == 0 and shape.web_searches == 0 and
            shape.messages == 1 and shape.message_text_bytes != 0 and shape.refusals == 0,
    };
}

/// What a codec decodes an Operation's response as: a summary the Host writes is an ordinary assistant response.
pub fn decodedAs(purpose: Purpose, host_compacts: bool) Purpose {
    return if (purpose == .compaction and !host_compacts) .compaction else .assistant_response;
}

pub fn completesTurn(output: OutputFact, pending_messages: u64) bool {
    return output == .answer and pending_messages == 0;
}

pub fn recoversOverflow(purpose: Purpose, context_changed: bool, compacts: bool) bool {
    return compacts and purpose == .assistant_response and context_changed;
}

pub const Previous = struct {
    purpose: Purpose,
    context_overflow: bool,
    turn_active: bool,
    same_input_prefix: bool,
};

pub const CompactionFacts = struct {
    previous: ?Previous = null,
    trigger: ?u64,
    /// The Session's pinned codec compacts (codecs.compacts). A codec that does not never gets a compaction Operation.
    compacts: bool,
    context_changed: bool,
    usage_tokens: ?u64,
    uncovered_bytes: u64,
    unknown_images: u64 = 0,
    impossible_images: u64 = 0,
    image_tokens: u64 = 0,
    builtin_instruction_bytes: u64 = 0,
    output_reservation: u64,
};

pub fn forcedPurpose(prior: ?Previous, trigger: ?u64, compacts: bool) ?Purpose {
    if (!compacts) return .assistant_response;
    const previous = prior orelse return .assistant_response;
    if (previous.turn_active and previous.context_overflow) return .compaction;
    if (previous.purpose == .compaction and (previous.turn_active or previous.same_input_prefix)) return .assistant_response;
    if (trigger == null) return .assistant_response;
    return null;
}

pub fn nextPurpose(facts: CompactionFacts) Purpose {
    const pressure = comparedPressure(facts) orelse return forcedPurpose(facts.previous, facts.trigger, facts.compacts) orelse .assistant_response;
    return if (pressure >= facts.trigger.?) .compaction else .assistant_response;
}

pub fn comparedPressure(facts: CompactionFacts) ?u64 {
    if (forcedPurpose(facts.previous, facts.trigger, facts.compacts) != null or !facts.context_changed) return null;
    return (facts.usage_tokens orelse 0) +| @as(u64, @intCast(estimatedBytes(facts) / 4)) +| facts.image_tokens +| facts.output_reservation;
}

fn estimatedBytes(facts: CompactionFacts) u128 {
    return @as(u128, facts.uncovered_bytes) + if (facts.usage_tokens == null) facts.builtin_instruction_bytes else @as(u64, 0);
}

pub fn compactingBytes(facts: CompactionFacts) ?u64 {
    var none = facts;
    none.uncovered_bytes = 0;
    const pressure = comparedPressure(none) orelse return null;
    const trigger = facts.trigger.?;
    if (pressure >= trigger) return null;
    const limit = @as(u128, trigger - pressure) * 4 - estimatedBytes(none) % 4;
    return std.math.cast(u64, limit);
}

pub const Pressure = enum { weighed, over };

pub const Preparation = struct { matching: bool, ready: bool };

pub const Weighing = union(enum) {
    unguarded,
    compact,
    prepared,
    candidate: u64,

    pub fn of(purpose: Purpose, compacting: ?u64, pressure: Pressure, preparation: Preparation) Weighing {
        if (purpose == .compaction) return .unguarded;
        const limit = compacting orelse return .unguarded;
        return switch (pressure) {
            .over => .compact,
            .weighed => if (preparation.matching and preparation.ready) .prepared else .{ .candidate = limit },
        };
    }
};

pub const Prepared = union(enum) {
    compact,
    parts: u64,

    pub fn of(adjusted: ?u64) Prepared {
        const limit = adjusted orelse return .compact;
        return .{ .parts = @min(limit, std.math.maxInt(i64)) };
    }
};

test "a ready preparation still over the band compacts, and one inside it guards parts at the adjusted limit capped to i64" {
    const Row = struct { adjusted: ?u64, want: Prepared };
    for ([_]Row{
        .{ .adjusted = null, .want = .compact },
        .{ .adjusted = 0, .want = .{ .parts = 0 } },
        .{ .adjusted = 4096, .want = .{ .parts = 4096 } },
        .{ .adjusted = std.math.maxInt(i64), .want = .{ .parts = std.math.maxInt(i64) } },
        .{ .adjusted = std.math.maxInt(u64), .want = .{ .parts = std.math.maxInt(i64) } },
    }) |row| try std.testing.expectEqual(row.want, Prepared.of(row.adjusted));
}

test "output facts do not encode the Turn continuation decision" {
    for ([_]Purpose{ .assistant_response, .compaction }) |purpose| {
        for ([_]u64{ 0, 2 }) |calls| {
            const fact = outputFact(purpose, calls);
            try std.testing.expectEqual(if (purpose == .compaction) OutputFact.compacted else if (calls != 0) OutputFact.tool_proposals else OutputFact.answer, fact);
            try std.testing.expectEqual(purpose == .assistant_response and calls == 0, completesTurn(fact, 0));
            try std.testing.expect(!completesTurn(fact, 3));
        }
    }
    try std.testing.expect(recoversOverflow(.assistant_response, true, true));
    try std.testing.expect(!recoversOverflow(.assistant_response, false, true));
    try std.testing.expect(!recoversOverflow(.compaction, true, true));
    try std.testing.expect(!recoversOverflow(.compaction, false, true));
}

test "every provider output is accepted context history" {
    for (std.enums.values(OutputFact)) |fact| try std.testing.expect(contains(&accepted, Resolution.of(fact)));
}

test "compaction purpose respects recovery prefix and both sides of pressure" {
    var facts: CompactionFacts = .{
        .trigger = 100,
        .compacts = true,
        .context_changed = true,
        .usage_tokens = 83,
        .uncovered_bytes = 51,
        .output_reservation = 4,
    };
    try std.testing.expectEqual(Purpose.assistant_response, nextPurpose(facts));
    facts.previous = .{ .purpose = .assistant_response, .context_overflow = false, .turn_active = false, .same_input_prefix = false };
    try std.testing.expectEqual(Purpose.assistant_response, nextPurpose(facts));
    facts.uncovered_bytes = 52;
    try std.testing.expectEqual(Purpose.compaction, nextPurpose(facts));
    facts.context_changed = false;
    try std.testing.expectEqual(Purpose.assistant_response, nextPurpose(facts));
    facts.previous.?.context_overflow = true;
    facts.previous.?.turn_active = true;
    facts.trigger = null;
    try std.testing.expectEqual(Purpose.compaction, nextPurpose(facts));
    facts.previous.?.purpose = .compaction;
    facts.previous.?.context_overflow = false;
    try std.testing.expectEqual(Purpose.assistant_response, nextPurpose(facts));
    facts.previous.?.turn_active = false;
    facts.previous.?.same_input_prefix = true;
    facts.trigger = 0;
    facts.context_changed = true;
    try std.testing.expectEqual(Purpose.assistant_response, nextPurpose(facts));
    facts.previous.?.same_input_prefix = false;
    try std.testing.expectEqual(Purpose.compaction, nextPurpose(facts));
    facts.trigger = std.math.maxInt(u64);
    facts.usage_tokens = std.math.maxInt(u64) - 1;
    try std.testing.expectEqual(Purpose.compaction, nextPurpose(facts));
}

test "a compared pressure decides compaction exactly when it reaches the trigger" {
    const previous = [_]?Previous{ null, .{ .purpose = .assistant_response, .context_overflow = false, .turn_active = true, .same_input_prefix = false }, .{ .purpose = .assistant_response, .context_overflow = true, .turn_active = true, .same_input_prefix = false }, .{ .purpose = .compaction, .context_overflow = false, .turn_active = true, .same_input_prefix = false }, .{ .purpose = .compaction, .context_overflow = false, .turn_active = false, .same_input_prefix = true }, .{ .purpose = .compaction, .context_overflow = false, .turn_active = false, .same_input_prefix = false } };
    const compares = [_]bool{ false, true, false, false, false, true };
    for (previous, compares) |prior, open| for ([_]?u64{ null, 1, 100 }) |trigger| for ([_]bool{ false, true }) |changed| for ([_]u64{ 0, 99, 100, 400 }) |bytes| {
        const facts: CompactionFacts = .{ .previous = prior, .trigger = trigger, .compacts = true, .context_changed = changed, .usage_tokens = 0, .uncovered_bytes = bytes, .output_reservation = 0 };
        const pressure = comparedPressure(facts);
        try std.testing.expectEqual(open and trigger != null and changed, pressure != null);
        if (pressure) |value| {
            try std.testing.expectEqual(bytes / 4, value);
            try std.testing.expectEqual(value >= trigger.?, nextPurpose(facts) == .compaction);
        }
        var none = facts;
        none.uncovered_bytes = 0;
        const compacts = nextPurpose(none) == .compaction or if (compactingBytes(facts)) |limit| bytes >= limit else false;
        try std.testing.expectEqual(compacts, nextPurpose(facts) == .compaction);
    };
}

test "built-in instruction pressure preserves byte remainders thresholds and saturation" {
    const maximum = std.math.maxInt(u64);
    for ([_]u64{ 0, 1, 2, 3, 4, 7, 1000, 1001, 1002, maximum - 3, maximum }) |builtin| {
        for ([_]?u64{ null, 0, 1, maximum - 1, maximum }) |usage| {
            for ([_]u64{ 0, 1, 3, maximum }) |reservation| {
                for ([_]u64{ 1, 2, 100, maximum / 4, maximum }) |trigger| {
                    for ([_]u64{ 0, 1, 2, 3, 4, 399, 400, 401, maximum - 3, maximum }) |bytes| {
                        const facts: CompactionFacts = .{
                            .previous = .{ .purpose = .assistant_response, .context_overflow = false, .turn_active = false, .same_input_prefix = false },
                            .trigger = trigger,
                            .compacts = true,
                            .context_changed = true,
                            .usage_tokens = usage,
                            .uncovered_bytes = bytes,
                            .builtin_instruction_bytes = builtin,
                            .output_reservation = reservation,
                        };
                        const expected = @min(@as(u128, maximum), @as(u128, usage orelse 0) +
                            (@as(u128, bytes) + (if (usage == null) builtin else @as(u64, 0))) / 4 + reservation);
                        try std.testing.expectEqual(@as(u64, @intCast(expected)), comparedPressure(facts).?);
                        try std.testing.expectEqual(expected >= trigger, nextPurpose(facts) == .compaction);
                        var none = facts;
                        none.uncovered_bytes = 0;
                        const reaches = nextPurpose(none) == .compaction or if (compactingBytes(facts)) |limit| bytes >= limit else false;
                        try std.testing.expectEqual(expected >= trigger, reaches);
                        if (compactingBytes(facts)) |limit| {
                            var at = facts;
                            at.uncovered_bytes = limit;
                            try std.testing.expectEqual(Purpose.compaction, nextPurpose(at));
                            at.uncovered_bytes = limit - 1;
                            try std.testing.expectEqual(Purpose.assistant_response, nextPurpose(at));
                            at.uncovered_bytes = limit +| 1;
                            try std.testing.expectEqual(Purpose.compaction, nextPurpose(at));
                        }
                    }
                }
            }
        }
    }
}

test "a codec that does not compact is never admitted a compaction, over the trigger or after overflow" {
    const overflow: Previous = .{ .purpose = .assistant_response, .context_overflow = true, .turn_active = true, .same_input_prefix = false };
    const settled: Previous = .{ .purpose = .assistant_response, .context_overflow = false, .turn_active = false, .same_input_prefix = false };
    const cases = [_]struct { previous: Previous, bytes: u64, pressure: bool }{
        .{ .previous = settled, .bytes = 0, .pressure = false },
        .{ .previous = settled, .bytes = 400, .pressure = true },
        .{ .previous = overflow, .bytes = 0, .pressure = false },
    };
    for ([_]bool{ true, false }) |compacts| for ([_]?u64{ 100, null }) |trigger| for (cases) |case| {
        const facts: CompactionFacts = .{
            .previous = case.previous,
            .trigger = trigger,
            .compacts = compacts,
            .context_changed = true,
            .usage_tokens = 0,
            .uncovered_bytes = case.bytes,
            .output_reservation = 0,
        };
        const expected: Purpose = if (compacts and (case.previous.context_overflow or (case.pressure and trigger != null))) .compaction else .assistant_response;
        try std.testing.expectEqual(expected, nextPurpose(facts));
        try std.testing.expectEqual(compacts, recoversOverflow(.assistant_response, true, compacts));
    };
}

test "each candidate accepts exactly its own output shape, and a Host summary that acts is asked again" {
    try std.testing.expectEqual(Candidate.assistant_response, Candidate.of(.assistant_response, .host));
    try std.testing.expectEqual(Candidate.provider_compaction, Candidate.of(.compaction, .provider));
    try std.testing.expectEqual(Candidate.host_summary, Candidate.of(.compaction, .host));
    const summary: OutputShape = .{ .messages = 1, .message_text_bytes = 5 };
    const anchor: OutputShape = .{ .compactions = 1, .messages = 1, .message_text_bytes = 5 };
    const answer_with_call: OutputShape = .{ .calls = 1, .messages = 1, .message_text_bytes = 5 };
    const a: Candidate.Verdict = .accepted;
    const c: Candidate.Verdict = .contradictory;
    const again: Candidate.Verdict = .ask_again;
    // Columns follow Candidate: assistant_response, provider_compaction, host_summary.
    const cases = [_]struct { shape: OutputShape, verdicts: [3]Candidate.Verdict }{
        .{ .shape = summary, .verdicts = .{ a, c, a } },
        .{ .shape = anchor, .verdicts = .{ c, a, c } },
        .{ .shape = answer_with_call, .verdicts = .{ a, c, again } },
        .{ .shape = .{ .calls = 2 }, .verdicts = .{ a, c, again } },
        .{ .shape = .{}, .verdicts = .{ a, c, c } },
        .{ .shape = .{ .messages = 1 }, .verdicts = .{ a, c, c } },
        .{ .shape = .{ .messages = 2, .message_text_bytes = 9 }, .verdicts = .{ a, c, c } },
        .{ .shape = .{ .messages = 1, .message_text_bytes = 5, .refusals = 1 }, .verdicts = .{ a, c, c } },
        .{ .shape = .{ .messages = 1, .message_text_bytes = 5, .web_searches = 1 }, .verdicts = .{ a, c, again } },
        .{ .shape = .{ .compactions = 2 }, .verdicts = .{ c, c, c } },
        .{ .shape = .{ .compactions = 1, .calls = 1 }, .verdicts = .{ c, c, c } },
        .{ .shape = .{ .compactions = 1, .web_searches = 1 }, .verdicts = .{ c, c, c } },
        .{ .shape = .{ .compactions = 1, .empty_compactions = 1 }, .verdicts = .{ c, c, c } },
        .{ .shape = .{ .empty_compactions = 1, .messages = 1, .message_text_bytes = 5 }, .verdicts = .{ c, c, c } },
        .{ .shape = .{ .empty_compactions = 1, .calls = 1 }, .verdicts = .{ c, c, c } },
    };
    for (cases) |case| for (std.enums.values(Candidate), case.verdicts) |candidate, expected| {
        try std.testing.expectEqual(expected, candidate.judge(case.shape));
    };
}

test "a Host summary decodes as a response" {
    try std.testing.expectEqual(Purpose.compaction, decodedAs(.compaction, false));
    try std.testing.expectEqual(Purpose.assistant_response, decodedAs(.compaction, true));
    for ([_]bool{ false, true }) |has_instructions| try std.testing.expectEqual(Purpose.assistant_response, decodedAs(.assistant_response, has_instructions));
}

test "an admission inside the compacting band compacts when over, uses a matching ready preparation, or weighs a candidate" {
    const none: Preparation = .{ .matching = false, .ready = false };
    const stale: Preparation = .{ .matching = false, .ready = true };
    const unready: Preparation = .{ .matching = true, .ready = false };
    const ready: Preparation = .{ .matching = true, .ready = true };
    const cases = [_]struct { purpose: Purpose, compacting: ?u64, pressure: Pressure, preparation: Preparation, expected: Weighing }{
        .{ .purpose = .compaction, .compacting = 40, .pressure = .over, .preparation = ready, .expected = .unguarded },
        .{ .purpose = .compaction, .compacting = 40, .pressure = .weighed, .preparation = ready, .expected = .unguarded },
        .{ .purpose = .compaction, .compacting = null, .pressure = .weighed, .preparation = none, .expected = .unguarded },
        .{ .purpose = .assistant_response, .compacting = null, .pressure = .over, .preparation = ready, .expected = .unguarded },
        .{ .purpose = .assistant_response, .compacting = null, .pressure = .weighed, .preparation = none, .expected = .unguarded },
        .{ .purpose = .assistant_response, .compacting = 40, .pressure = .over, .preparation = none, .expected = .compact },
        .{ .purpose = .assistant_response, .compacting = 40, .pressure = .over, .preparation = ready, .expected = .compact },
        .{ .purpose = .assistant_response, .compacting = 40, .pressure = .weighed, .preparation = ready, .expected = .prepared },
        .{ .purpose = .assistant_response, .compacting = 40, .pressure = .weighed, .preparation = none, .expected = .{ .candidate = 40 } },
        .{ .purpose = .assistant_response, .compacting = 40, .pressure = .weighed, .preparation = stale, .expected = .{ .candidate = 40 } },
        .{ .purpose = .assistant_response, .compacting = 40, .pressure = .weighed, .preparation = unready, .expected = .{ .candidate = 40 } },
        .{ .purpose = .assistant_response, .compacting = 0, .pressure = .weighed, .preparation = none, .expected = .{ .candidate = 0 } },
        .{ .purpose = .assistant_response, .compacting = std.math.maxInt(u64), .pressure = .weighed, .preparation = none, .expected = .{ .candidate = std.math.maxInt(u64) } },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, Weighing.of(case.purpose, case.compacting, case.pressure, case.preparation));
}
