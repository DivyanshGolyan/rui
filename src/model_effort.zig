const std = @import("std");
const catalog = @import("model_catalog.zig");
const capability = @import("model_capability.zig");
const provider_route = @import("provider_route.zig");
const ReasoningEffort = catalog.ReasoningEffort;

pub fn offered(facts: []const catalog.Entry, protocols: provider_route.Protocols, model: []const u8) catalog.Efforts {
    var efforts: catalog.Efforts = .empty;
    for (std.enums.values(ReasoningEffort)) |effort| {
        const codec = protocols.creation(model, effort);
        if (protocols.formats != null and codec == null) continue;
        if (capability.admitsReasoningEffort(facts, codec, model, effort)) efforts.insert(effort);
    }
    return efforts;
}

pub const Selection = union(enum) {
    adjustable,
    session_fixed: ReasoningEffort,

    pub fn of(model: []const u8, effort: ?ReasoningEffort) Selection {
        if (effort == .persistent and catalog.offersPersistentReasoning(model)) return .{ .session_fixed = .persistent };
        return .adjustable;
    }

    pub fn canChangeTo(self: Selection, target: Selection) bool {
        return switch (self) {
            .adjustable => target == .adjustable,
            .session_fixed => |level| target == .session_fixed and level == target.session_fixed,
        };
    }
};

test "the offered efforts use only the supplied facts and creation protocol" {
    const id = "gpt-6.3-astra";
    const custom = [_]catalog.Entry{.{ .provider = "custom", .id = id, .context_window = null, .efforts = .init(.{ .low = true }) }};
    const limited = offered(&custom, .{ .formats = .{ .fixed = .{ .codec = .@"open-responses/1", .web_search = false } } }, id);
    try std.testing.expect(limited.contains(.low));
    try std.testing.expect(!limited.contains(.high));
    try std.testing.expect(!limited.contains(.persistent));
    const plan = offered(&custom, .ofProvider(.chatgpt), id);
    try std.testing.expectEqual(@import("build_options").bundled_tools, plan.contains(.persistent));
    const hosted = offered(&custom, provider_route.builtIns(.endpoint).protocols("openai"), id);
    try std.testing.expect(hosted.contains(.persistent));
    try std.testing.expect(!plan.contains(.high));
    const unknown = offered(&.{}, .{ .formats = .{ .fixed = .{ .codec = .@"open-responses/1", .web_search = false } } }, id);
    try std.testing.expect(unknown.contains(.high));
    try std.testing.expect(!unknown.contains(.persistent));
}

test "session-fixed effort cannot be entered or left even when the effort name stays the same" {
    const high: Selection = .{ .session_fixed = .high };
    const ordinary = Selection.of("another-model", .high);
    try std.testing.expect(!ordinary.canChangeTo(high));
    try std.testing.expect(!high.canChangeTo(ordinary));
    try std.testing.expect(high.canChangeTo(high));
    try std.testing.expect(!high.canChangeTo(.{ .session_fixed = .max }));
    try std.testing.expect(ordinary.canChangeTo(.of("another-model", .max)));
}
