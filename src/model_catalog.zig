const std = @import("std");
pub const BuiltinInstructions = enum {
    generic,
    luna,
    terra,
    sol,
    astra,
    sol_astra_6_2,
    astra_6_3,

    pub fn bytes(self: BuiltinInstructions) []const u8 {
        return switch (self) {
            .generic => "",
            .luna => @embedFile("model_instructions/luna.txt"),
            .terra, .astra => @embedFile("model_instructions/terra-astra.txt"),
            .sol => @embedFile("model_instructions/sol.txt"),
            .sol_astra_6_2 => @embedFile("model_instructions/sol-astra-62.txt"),
            .astra_6_3 => @embedFile("model_instructions/astra-63.txt"),
        };
    }
};

pub fn builtinInstructions(model: []const u8) BuiltinInstructions {
    const reviewed = .{
        .{ "gpt-6-luna", BuiltinInstructions.luna },
        .{ "gpt-6.1-terra", BuiltinInstructions.terra },
        .{ "gpt-6.1-sol", BuiltinInstructions.sol },
        .{ "gpt-6-astra", BuiltinInstructions.astra },
        .{ "gpt-6.2-sol", BuiltinInstructions.sol_astra_6_2 },
        .{ "gpt-6.2-astra", BuiltinInstructions.sol_astra_6_2 },
        .{ "gpt-6.3-astra", BuiltinInstructions.astra_6_3 },
    };
    inline for (reviewed) |entry| if (std.mem.eql(u8, model, entry[0])) return entry[1];
    return .generic;
}

pub const persistent_reasoning_ids = [_][]const u8{"gpt-6.3-astra"};

pub fn offersPersistentReasoning(model: []const u8) bool {
    for (persistent_reasoning_ids) |id| if (std.mem.eql(u8, model, id)) return true;
    return false;
}

pub const ImageCapability = enum { supported, unsupported, unknown };

pub fn imageCapability(model: []const u8) ImageCapability {
    if (containsId(&facts.image_supported_ids, model)) return .supported;
    if (containsId(&facts.image_unsupported_ids, model)) return .unsupported;
    return .unknown;
}

fn containsId(ids: []const []const u8, id: []const u8) bool {
    var start: usize = 0;
    var end = ids.len;
    while (start < end) {
        const mid = start + (end - start) / 2;
        switch (std.mem.order(u8, id, ids[mid])) {
            .eq => return true,
            .lt => end = mid,
            .gt => start = mid + 1,
        }
    }
    return false;
}

// OpenAI images and vision guide, checked 2026-11-18: these rules apply to auto detail
// on the API route only. https://developers.openai.com/api/docs/guides/images-vision.md
pub const ImageCostRule = enum { astra_auto, gpt41_auto };
pub fn imageCostRule(provider: []const u8, model: []const u8) ?ImageCostRule {
    if (!std.mem.eql(u8, provider, "openai")) return null;
    if (std.mem.eql(u8, model, "gpt-6-astra")) return .astra_auto;
    if (std.mem.eql(u8, model, "gpt-4.1")) return .gpt41_auto;
    return null;
}

test "image cost facts are exact and provider qualified" {
    try std.testing.expectEqual(ImageCostRule.astra_auto, imageCostRule("openai", "gpt-6-astra").?);
    try std.testing.expectEqual(ImageCostRule.gpt41_auto, imageCostRule("openai", "gpt-4.1").?);
    for ([_][]const u8{ "codex", "chatgpt" }) |provider| {
        try std.testing.expect(imageCostRule(provider, "gpt-6-astra") == null);
        try std.testing.expect(imageCostRule(provider, "gpt-4.1") == null);
    }
    try std.testing.expect(imageCostRule("openai", "gpt-4.1-mini") == null);
    try std.testing.expect(imageCostRule("openai", "GPT-6-ASTRA") == null);
}

test "image capability uses exact sourced facts and preserves unknown" {
    try std.testing.expectEqual(ImageCapability.supported, imageCapability("gpt-4.1"));
    for ([_][]const u8{ "gpt-3.5-turbo", "gpt-3.5-turbo-0125", "gpt-3.5-turbo-1106", "gpt-3.5-turbo-instruct" }) |id|
        try std.testing.expectEqual(ImageCapability.unsupported, imageCapability(id));
    for ([_][]const u8{ "future-model", "GPT-3.5-TURBO", "gpt-3.5-turbo-next" }) |id|
        try std.testing.expectEqual(ImageCapability.unknown, imageCapability(id));
}

pub const max_model_bytes = 256;

pub const ReasoningEffort = enum { none, low, medium, high, xhigh, max, persistent };

pub fn validModelSyntax(model: []const u8) bool {
    if (model.len == 0 or model.len > max_model_bytes) return false;
    for (model) |byte| if (byte < 0x21 or byte > 0x7e) return false;
    return true;
}

pub const EffortScope = enum { adjustable, session_fixed };

pub fn effortScope(model: []const u8, effort: ?ReasoningEffort) EffortScope {
    if (effort == .persistent and offersPersistentReasoning(model)) return .session_fixed;
    return .adjustable;
}

pub const Efforts = std.enums.EnumSet(ReasoningEffort);

pub const Entry = struct {
    id: []const u8,
    context_window: ?u32,
    output_limit: ?u32 = null,
    efforts: Efforts,
    openai_listed: bool,
};

pub const facts = if (@import("builtin").is_test) @import("model_catalog_test_facts.zig") else snapshot;
const snapshot = @import("model_catalog_snapshot.zig");
pub const shipped = facts.entries(Entry);

pub const openai_ids = blk: {
    @setEvalBranchQuota(20000);
    var count: usize = 0;
    for (shipped) |entry| if (entry.openai_listed) {
        count += 1;
    };
    var ids: [count][]const u8 = undefined;
    var at: usize = 0;
    for (shipped) |entry| if (entry.openai_listed) {
        ids[at] = entry.id;
        at += 1;
    };
    break :blk ids;
};

// OpenAI: its model list serves gpt-realtime models, which models.dev stopped listing
// (2026-12-12), so the generated families no longer cover them.
const listed_non_chat_families = [_][]const u8{"gpt-realtime"};

pub fn canChat(id: []const u8) bool {
    return canChatIn(facts, shipped, id);
}

fn canChatIn(comptime chat_facts: type, entries: []const Entry, id: []const u8) bool {
    const excluded = blk: {
        var start: usize = 0;
        var end = chat_facts.non_chat_ids.len;
        while (start < end) {
            const mid = start + (end - start) / 2;
            switch (std.mem.order(u8, id, chat_facts.non_chat_ids[mid])) {
                .eq => break :blk true,
                .lt => end = mid,
                .gt => start = mid + 1,
            }
        }
        break :blk false;
    };
    if (find(entries, id) != null) return !excluded;
    for (chat_facts.non_chat_families ++ listed_non_chat_families) |family| {
        if (inFamily(id, family)) return false;
    }
    return true;
}

pub fn inFamily(id: []const u8, family: []const u8) bool {
    return std.mem.eql(u8, id, family) or
        (std.mem.startsWith(u8, id, family) and id.len > family.len and id[family.len] == '-');
}

pub fn find(entries: []const Entry, id: []const u8) ?*const Entry {
    var start: usize = 0;
    var end = entries.len;
    while (start < end) {
        const mid = start + (end - start) / 2;
        switch (std.mem.order(u8, entries[mid].id, id)) {
            .eq => return &entries[mid],
            .lt => start = mid + 1,
            .gt => end = mid,
        }
    }
    return null;
}

test "model catalog lookup is exact and case sensitive" {
    const entries: []const Entry = &.{
        .{ .id = "a", .context_window = null, .efforts = .{}, .openai_listed = false },
        .{ .id = "c", .context_window = 42, .efforts = .init(.{ .high = true }), .openai_listed = true },
    };
    try std.testing.expect(find(&.{}, "a") == null);
    try std.testing.expectEqualStrings("a", find(entries, "a").?.id);
    try std.testing.expectEqual(@as(?u32, 42), find(entries, "c").?.context_window);
    for ([_][]const u8{ "", "A", "b", "cc", "z" }) |id|
        try std.testing.expect(find(entries, id) == null);
}

test "model catalog shipped facts are sorted unique and valid" {
    const released = comptime snapshot.entries(Entry);
    inline for (.{ shipped, released }) |entries| for (entries, 0..) |entry, i| {
        try std.testing.expect(validModelSyntax(entry.id));
        if (i != 0) try std.testing.expect(std.mem.order(u8, entries[i - 1].id, entry.id) == .lt);
    };
    const recommended = find(released, @import("product_defaults.zig").recommended_model).?;
    try std.testing.expect(recommended.openai_listed);
    const sol = find(released, "gpt-6.1-sol").?;
    try std.testing.expectEqual(@as(?u32, 1050000), sol.context_window);
    try std.testing.expectEqual(Efforts.init(.{ .low = true, .medium = true, .high = true, .xhigh = true, .max = true }), sol.efforts);
    const terra = find(released, "gpt-6.1-terra").?;
    try std.testing.expect(terra.efforts.contains(.none));
    for ([_][]const u8{ "gpt-6.2-sol", "gpt-6.2-astra" }) |id| {
        const entry = find(released, id).?;
        try std.testing.expect(entry.openai_listed);
        try std.testing.expectEqual(@as(?u32, 1050000), entry.context_window);
        try std.testing.expectEqual(Efforts.init(.{ .low = true, .medium = true, .high = true, .xhigh = true, .max = true }), entry.efforts);
    }
}

test "model catalog effort bits are part of the Store format" {
    const cases = .{
        .{ .none, 1 },
        .{ .low, 2 },
        .{ .medium, 4 },
        .{ .high, 8 },
        .{ .xhigh, 16 },
        .{ .max, 32 },
        .{ .persistent, 64 },
    };
    try std.testing.expectEqual(@as(usize, 7), std.enums.values(ReasoningEffort).len);
    inline for (cases) |case| {
        try std.testing.expectEqual(@as(u8, case[1]), @as(u8, @intCast(Efforts.initOne(case[0]).bits.mask)));
    }
}

test "model catalog chat facts cover exact types modalities and whole non-chat families" {
    inline for (.{ facts, snapshot }) |source| {
        const entries = comptime source.entries(Entry);
        for (source.non_chat_ids, 0..) |id, at| {
            try std.testing.expect(find(entries, id) != null);
            try std.testing.expect(!canChatIn(source, entries, id));
            if (at != 0) try std.testing.expect(std.mem.order(u8, source.non_chat_ids[at - 1], id) == .lt);
        }
        for (source.non_chat_families) |family| {
            var represented = false;
            for (entries) |entry| {
                if (!inFamily(entry.id, family)) continue;
                represented = true;
                try std.testing.expect(!canChatIn(source, entries, entry.id));
            }
            try std.testing.expect(represented);
        }
    }
    for ([_][]const u8{ "gpt-6.1-sol", "gpt-4.1", "future-chat", "gpt-imagery-next", "text-embeddingish-next" }) |id| try std.testing.expect(canChat(id));
    for ([_][]const u8{ "gpt-image-1-mini", "text-embedding-3-large", "gpt-realtime-2.1", "openai/whisper-1", "gpt-image-future", "text-embedding-future", "gpt-realtime-future" }) |id| try std.testing.expect(!canChat(id));
}

test "persistent reasoning is a reviewed fact of exact model identities" {
    try std.testing.expect(offersPersistentReasoning("gpt-6.3-astra"));
    for ([_][]const u8{ "", "gpt-6.2-astra", "gpt-6.3-sol", "GPT-6.3-ASTRA", "gpt-6.3-astra-extra", "openai/gpt-6.3-astra", "future-chat" }) |model|
        try std.testing.expect(!offersPersistentReasoning(model));
}

test "built-in instructions select only seven exact requested model identities" {
    const cases = .{
        .{ "gpt-6-luna", BuiltinInstructions.luna, @embedFile("model_instructions/luna.txt") },
        .{ "gpt-6.1-terra", BuiltinInstructions.terra, @embedFile("model_instructions/terra-astra.txt") },
        .{ "gpt-6.1-sol", BuiltinInstructions.sol, @embedFile("model_instructions/sol.txt") },
        .{ "gpt-6-astra", BuiltinInstructions.astra, @embedFile("model_instructions/terra-astra.txt") },
        .{ "gpt-6.2-sol", BuiltinInstructions.sol_astra_6_2, @embedFile("model_instructions/sol-astra-62.txt") },
        .{ "gpt-6.2-astra", BuiltinInstructions.sol_astra_6_2, @embedFile("model_instructions/sol-astra-62.txt") },
        .{ "gpt-6.3-astra", BuiltinInstructions.astra_6_3, @embedFile("model_instructions/astra-63.txt") },
    };
    inline for (cases) |case| {
        try std.testing.expectEqual(case[1], builtinInstructions(case[0]));
        try std.testing.expectEqualStrings(case[2], builtinInstructions(case[0]).bytes());
    }
    for ([_][]const u8{ "", "gpt-6-sol", "gpt-6-terra", "gpt-6.1-luna", "GPT-6-LUNA", "openai/gpt-6-luna", "gpt-6-luna-extra", "gpt-6-lun", "gpt-6.1-sol-extra", "gpt-6-astra-2026", "gpt-6.2-terra", "gpt-6.2-sol-extra", "gpt-6.3-sol", "gpt-6.3-astra-extra", "future-chat" }) |model| {
        try std.testing.expectEqual(BuiltinInstructions.generic, builtinInstructions(model));
        try std.testing.expectEqualStrings("", builtinInstructions(model).bytes());
    }
}
