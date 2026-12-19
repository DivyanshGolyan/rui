const std = @import("std");
const catalog = @import("model_catalog.zig");
const capability = @import("model_capability.zig");
const separator = @import("widgets/glyphs.zig").get(.unicode).separator;
const PermissionMode = @import("cli_value.zig").PermissionMode;

pub const permission_choices = [_]PermissionMode{ .bypass, .ask };

pub fn permission(mode: PermissionMode) []const u8 {
    return switch (mode) {
        .bypass => "run without asking",
        .ask => "ask first",
    };
}

pub const permission_labels: [permission_choices.len][]const u8 = labels: {
    var all: [permission_choices.len][]const u8 = undefined;
    for (permission_choices, 0..) |mode, at| all[at] = permission(mode);
    break :labels all;
};

pub fn permissionChoice(mode: PermissionMode) usize {
    return std.mem.indexOfScalar(PermissionMode, &permission_choices, mode).?;
}

pub fn permissionAt(choice: usize) PermissionMode {
    return permission_choices[choice];
}

pub const effort_default = "model default";

pub const EffortChoices = struct {
    labels: [capacity][]const u8 = undefined,
    values: [capacity]?catalog.ReasoningEffort = undefined,
    blocked: std.StaticBitSet(capacity) = .empty,
    len: usize = 0,
    current: ?usize = null,

    const capacity = std.enums.values(catalog.ReasoningEffort).len + 1;

    pub fn of(shown: ?catalog.ReasoningEffort, model: []const u8, provider: ?@import("connection.zig").Name, saved: ?capability.EffortSelection) EffortChoices {
        var choices: EffortChoices = .{};
        if (saved) |current| if (current.scope == .session_fixed) {
            choices.add(current.effort, current.effort, .fixed);
            return choices;
        };
        choices.add(null, shown, .choose);
        var supported = capability.offeredEfforts(model, provider).iterator();
        while (supported.next()) |chosen| {
            const blocked = if (saved) |current| !current.canChangeTo(.of(model, chosen)) else false;
            choices.add(chosen, shown, if (blocked) .new_session else .choose);
        }
        return choices;
    }

    fn add(self: *EffortChoices, chosen: ?catalog.ReasoningEffort, shown: ?catalog.ReasoningEffort, action: enum { choose, new_session, fixed }) void {
        if (shown == chosen) self.current = self.len;
        self.values[self.len] = chosen;
        if (action != .choose) self.blocked.set(self.len);
        self.labels[self.len] = switch (action) {
            .choose => effort(chosen),
            .new_session => switch (chosen.?) {
                inline else => |value| @tagName(value) ++ separator ++ "new conversation",
            },
            .fixed => switch (chosen.?) {
                inline else => |value| @tagName(value) ++ separator ++ "fixed for this conversation",
            },
        };
        self.len += 1;
    }

    pub fn slice(self: *const EffortChoices) []const []const u8 {
        return self.labels[0..self.len];
    }

    pub fn effortAt(self: *const EffortChoices, choice: usize) ?catalog.ReasoningEffort {
        return self.values[choice];
    }
};

pub fn effort(chosen: ?catalog.ReasoningEffort) []const u8 {
    return if (chosen) |value| @tagName(value) else effort_default;
}

test "SUI-175 both settings surfaces name Permissions and Effort from one owner" {
    for (std.enums.values(PermissionMode)) |mode| {
        try std.testing.expectEqual(mode, permissionAt(permissionChoice(mode)));
        try std.testing.expectEqualStrings(permission(mode), permission_labels[permissionChoice(mode)]);
    }
    try std.testing.expectEqual(std.enums.values(PermissionMode).len, permission_labels.len);
    try std.testing.expectEqualSlices(PermissionMode, &.{ .bypass, .ask }, &permission_choices);
    try std.testing.expectEqualStrings("run without asking", permission_labels[0]);
    try std.testing.expectEqualStrings("ask first", permission_labels[1]);
    try std.testing.expectEqualStrings("model default", effort(null));
    for (std.enums.values(catalog.ReasoningEffort)) |chosen| try std.testing.expectEqualStrings(@tagName(chosen), effort(chosen));
}

test "effort choices distinguish new conversations, editable levels and fixed Sessions" {
    const model = "gpt-6.3-astra";
    const route = @import("provider_route.zig");
    const draft = EffortChoices.of(null, model, route.nameOf(.codex), null);
    try std.testing.expectEqualStrings(effort_default, draft.slice()[draft.current.?]);
    try std.testing.expectEqual(@as(?catalog.ReasoningEffort, null), draft.effortAt(0));
    try std.testing.expectEqualStrings("persistent", draft.slice()[draft.len - 1]);
    try std.testing.expect(!draft.blocked.isSet(draft.len - 1));
    const regular = EffortChoices.of(.high, model, route.nameOf(.codex), .of(model, .high));
    try std.testing.expectEqual(catalog.ReasoningEffort.high, regular.effortAt(regular.current.?).?);
    try std.testing.expectEqualStrings("persistent · new conversation", regular.slice()[regular.len - 1]);
    try std.testing.expect(regular.blocked.isSet(regular.len - 1));
    const fixed = EffortChoices.of(null, model, route.nameOf(.codex), .of(model, .persistent));
    try std.testing.expectEqual(@as(usize, 1), fixed.len);
    try std.testing.expectEqual(catalog.ReasoningEffort.persistent, fixed.effortAt(fixed.current.?).?);
    const unsupported = EffortChoices.of(.persistent, model, route.nameOf(.chatgpt), null);
    try std.testing.expectEqual(@as(?usize, null), unsupported.current);
}
