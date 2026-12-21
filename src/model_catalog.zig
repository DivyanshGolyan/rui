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

pub fn imageCapability(provider: ?[]const u8, model: []const u8) ImageCapability {
    const capability = bundled.lookup(provider orelse return .unknown, model) orelse return .unknown;
    return capability.image;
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

test "image capability uses the exact provider and model or stays unknown" {
    try std.testing.expectEqual(ImageCapability.supported, imageCapability("openai", "gpt-4.1"));
    try std.testing.expectEqual(ImageCapability.supported, imageCapability("llmgateway", "auto"));
    try std.testing.expectEqual(ImageCapability.unsupported, imageCapability("morph", "auto"));
    try std.testing.expectEqual(ImageCapability.unsupported, imageCapability("azure", "gpt-3.5-turbo-0125"));
    try std.testing.expectEqual(ImageCapability.unknown, imageCapability("openai", "gpt-3.5-turbo-0125"));
    try std.testing.expectEqual(ImageCapability.unknown, imageCapability(null, "gpt-4.1"));
    for ([_][]const u8{ "future-model", "GPT-4.1", "gpt-4.1-next" }) |id|
        try std.testing.expectEqual(ImageCapability.unknown, imageCapability("openai", id));
}

pub const max_model_bytes = 256;
pub const max_provider_bytes = 256;

pub const ReasoningEffort = enum { none, low, medium, high, xhigh, max, persistent };

pub fn validModelSyntax(model: []const u8) bool {
    return validIdentifier(model, max_model_bytes);
}

pub fn validProvider(provider: []const u8) bool {
    return validIdentifier(provider, max_provider_bytes);
}

fn validIdentifier(value: []const u8, limit: usize) bool {
    if (value.len == 0 or value.len > limit) return false;
    for (value) |byte| if (byte < 0x21 or byte > 0x7e) return false;
    return true;
}

pub const Efforts = std.enums.EnumSet(ReasoningEffort);

pub const Key = struct {
    provider: []const u8,
    id: []const u8,

    pub fn lessThan(_: void, a: Key, b: Key) bool {
        return switch (std.mem.order(u8, a.provider, b.provider)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.order(u8, a.id, b.id) == .lt,
        };
    }
};

pub const Selection = struct {
    providers: []const []const u8 = &.{},
    keys: []const Key = &.{},
};

pub const Entry = struct {
    provider: []const u8,
    id: []const u8,
    context_window: ?u32,
    output_limit: ?u32 = null,
    efforts: Efforts,

    pub fn key(self: Entry) Key {
        return .{ .provider = self.provider, .id = self.id };
    }
};

const snapshot = @import("model_catalog_snapshot.zig");
const bundled = Projection(if (@import("builtin").is_test) @import("model_catalog_test_facts.zig") else snapshot);
pub const shipped: []const Entry = &bundled.entries;

const Capability = struct { image: ImageCapability, chat: bool };

fn Projection(comptime source: type) type {
    const rows = source.records(struct { model: Entry, image: ImageCapability, chat: bool });
    return struct {
        const entries = blk: {
            @setEvalBranchQuota(rows.len + 1000);
            var models: [rows.len]Entry = undefined;
            for (rows, &models) |row, *model| model.* = row.model;
            break :blk models;
        };
        const capabilities = blk: {
            @setEvalBranchQuota(rows.len + 1000);
            var data: [rows.len]Capability = undefined;
            for (rows, &data) |row, *item| item.* = .{ .image = row.image, .chat = row.chat };
            break :blk data;
        };
        const families = source.nonChatFamilies(Key);

        fn lookup(provider: []const u8, id: []const u8) ?Capability {
            const range = providerRange(&entries, provider);
            const index = indexOf(entries[range.start..range.end], id) orelse return null;
            return capabilities[range.start + index];
        }

        fn chat(provider: []const u8, id: []const u8) bool {
            if (lookup(provider, id)) |capability| return capability.chat;
            const range = providerRange(families, provider);
            for (families[range.start..range.end]) |family| if (inFamily(id, family.id)) return false;
            return !(std.mem.eql(u8, provider, "openai") and inFamily(id, "gpt-realtime"));
        }
    };
}

pub fn canChat(provider: ?[]const u8, id: []const u8) bool {
    return bundled.chat(provider orelse return true, id);
}

pub fn inFamily(id: []const u8, family: []const u8) bool {
    return std.mem.eql(u8, id, family) or
        (std.mem.startsWith(u8, id, family) and id.len > family.len and id[family.len] == '-');
}

const Range = struct { start: usize, end: usize };

fn providerRange(entries: anytype, provider: []const u8) Range {
    var start: usize = 0;
    var end: usize = entries.len;
    while (start < end) {
        const mid = start + (end - start) / 2;
        if (std.mem.order(u8, entries[mid].provider, provider) == .lt) start = mid + 1 else end = mid;
    }
    const first = start;
    end = entries.len;
    while (start < end) {
        const mid = start + (end - start) / 2;
        if (std.mem.order(u8, entries[mid].provider, provider) == .gt) end = mid else start = mid + 1;
    }
    return .{ .start = first, .end = start };
}

pub fn forProvider(entries: []const Entry, provider: ?[]const u8) []const Entry {
    const range = providerRange(entries, provider orelse return &.{});
    return entries[range.start..range.end];
}

pub fn find(entries: []const Entry, id: []const u8) ?*const Entry {
    return &entries[indexOf(entries, id) orelse return null];
}

fn indexOf(entries: []const Entry, id: []const u8) ?usize {
    var start: usize = 0;
    var end: usize = entries.len;
    while (start < end) {
        const mid = start + (end - start) / 2;
        switch (std.mem.order(u8, entries[mid].id, id)) {
            .eq => return mid,
            .lt => start = mid + 1,
            .gt => end = mid,
        }
    }
    return null;
}

test "model catalog provider names are bounded printable non-space ASCII" {
    const long: [max_provider_bytes + 1]u8 = @splat('x');
    for ([_][]const u8{ "wafer.ai", "a/b", "!~", long[0..max_provider_bytes] }) |name| try std.testing.expect(validProvider(name));
    for ([_][]const u8{ "", "two words", "\t", "\x7f", "é", &long }) |name| try std.testing.expect(!validProvider(name));
}

test "model catalog lookup scopes repeated IDs to an exact case-sensitive provider range" {
    const entries: []const Entry = &.{
        .{ .provider = "a", .id = "b/c", .context_window = null, .efforts = .{} },
        .{ .provider = "a", .id = "c", .context_window = 42, .efforts = .init(.{ .high = true }) },
        .{ .provider = "a/b", .id = "c", .context_window = 7, .efforts = .{} },
        .{ .provider = "z", .id = "c", .context_window = 10, .efforts = .{} },
    };
    try std.testing.expect(forProvider(&.{}, "a").len == 0);
    for ([_]?[]const u8{ null, "", "A", "a/", "y", "zz" }) |provider|
        try std.testing.expect(forProvider(entries, provider).len == 0);
    const first = forProvider(entries, "a");
    try std.testing.expectEqual(@as(usize, 2), first.len);
    try std.testing.expect(find(&.{}, "a") == null);
    try std.testing.expectEqualStrings("b/c", find(first, "b/c").?.id);
    try std.testing.expectEqual(@as(?u32, 42), find(first, "c").?.context_window);
    try std.testing.expectEqual(@as(?u32, 7), find(forProvider(entries, "a/b"), "c").?.context_window);
    try std.testing.expectEqual(@as(?u32, 10), find(forProvider(entries, "z"), "c").?.context_window);
    for ([_][]const u8{ "", "C", "b", "cc", "z" }) |id| try std.testing.expect(find(first, id) == null);
}

test "model catalog shipped facts are sorted unique and valid" {
    const released: []const Entry = &Projection(snapshot).entries;
    inline for (.{ shipped, released }) |entries| for (entries, 0..) |entry, i| {
        try std.testing.expect(validProvider(entry.provider));
        try std.testing.expect(validModelSyntax(entry.id));
        if (i != 0) try std.testing.expect(Key.lessThan({}, entries[i - 1].key(), entry.key()));
    };
    const openai = forProvider(released, "openai");
    try std.testing.expect(find(openai, @import("product_defaults.zig").recommended_model) != null);
    for ([_][]const u8{ "gpt-6.1-sol", "gpt-6.2-sol", "gpt-6.2-astra" }) |id| {
        const entry = find(openai, id).?;
        try std.testing.expectEqual(@as(?u32, 1050000), entry.context_window);
        try std.testing.expectEqual(Efforts.init(.{ .low = true, .medium = true, .high = true, .xhigh = true, .max = true }), entry.efforts);
    }
    try std.testing.expect(find(openai, "gpt-6.1-terra").?.efforts.contains(.none));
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

test "model catalog excludes non-chat families only for the declaring provider" {
    inline for (.{ bundled, Projection(snapshot) }) |source| {
        for (source.families, 0..) |family, i| {
            if (i != 0) try std.testing.expect(Key.lessThan({}, source.families[i - 1], family));
            var represented = false;
            for (forProvider(&source.entries, family.provider)) |entry| {
                if (!inFamily(entry.id, family.id)) continue;
                represented = true;
                try std.testing.expect(!source.chat(entry.provider, entry.id));
            }
            try std.testing.expect(represented);
        }
    }
    for ([_][]const u8{ "gpt-6.1-sol", "gpt-4.1", "future-chat", "gpt-imagery-next", "text-embeddingish-next" }) |id| try std.testing.expect(canChat("openai", id));
    for ([_][]const u8{ "gpt-image-2", "text-embedding-3-large", "gpt-realtime-2.1", "gpt-image-future", "text-embedding-future", "gpt-realtime-future" }) |id| {
        try std.testing.expect(!canChat("openai", id));
        try std.testing.expect(canChat(null, id));
        try std.testing.expect(canChat("other", id));
    }
    for ([_][]const u8{ "gemini-3-pro-image-preview", "gemini-3-pro-image-next" }) |id| {
        try std.testing.expect(!canChat("edenai", id));
        try std.testing.expect(canChat("nano-gpt", id));
    }
    try std.testing.expect(!canChat("vercel", "openai/whisper-1"));
    try std.testing.expect(canChat("openai", "openai/whisper-1"));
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
