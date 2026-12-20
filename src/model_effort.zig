const std = @import("std");
const catalog = @import("model_catalog.zig");
const capability = @import("model_capability.zig");
const connection = @import("connection.zig");
const provider_route = @import("provider_route.zig");
const ReasoningEffort = catalog.ReasoningEffort;

pub fn offered(model: []const u8, name: ?connection.Name) catalog.Efforts {
    const provider = if (name) |value| provider_route.builtInOf(value) else null;
    const protocols: provider_route.Protocols = if (provider) |known| .ofProvider(known) else .{};
    var efforts: catalog.Efforts = .empty;
    for (std.enums.values(ReasoningEffort)) |effort| {
        if (capability.admitsReasoningEffort(catalog.shipped, protocols.creation(model, effort), model, effort)) efforts.insert(effort);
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

test "session-fixed effort cannot be entered or left even when the effort name stays the same" {
    const high: Selection = .{ .session_fixed = .high };
    const ordinary = Selection.of("another-model", .high);
    try std.testing.expect(!ordinary.canChangeTo(high));
    try std.testing.expect(!high.canChangeTo(ordinary));
    try std.testing.expect(high.canChangeTo(high));
    try std.testing.expect(!high.canChangeTo(.{ .session_fixed = .max }));
    try std.testing.expect(ordinary.canChangeTo(.of("another-model", .max)));
}
