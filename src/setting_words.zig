const std = @import("std");
const catalog = @import("model_catalog.zig");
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

/// The effort choices offered for one model: "model default" first, then each effort the model
/// supports, in catalog order, with the one now in effect marked.
pub const EffortChoices = struct {
    labels: [std.enums.values(catalog.ReasoningEffort).len + 1][]const u8 = undefined,
    len: usize = 0,
    current: ?usize = null,

    /// The choices for `model` in the shipped catalog.
    pub fn forModel(shown: ?catalog.ReasoningEffort, model: []const u8) EffortChoices {
        var supported: std.EnumSet(catalog.ReasoningEffort) = .empty;
        for (std.enums.values(catalog.ReasoningEffort)) |chosen| {
            if (@import("model_capability.zig").supportsReasoningEffort(catalog.shipped, model, chosen)) supported.insert(chosen);
        }
        return .of(shown, supported);
    }

    pub fn of(shown: ?catalog.ReasoningEffort, supported: std.EnumSet(catalog.ReasoningEffort)) EffortChoices {
        var choices: EffortChoices = .{ .current = if (shown == null) 0 else null };
        choices.labels[0] = effort_default;
        choices.len = 1;
        for (std.enums.values(catalog.ReasoningEffort)) |chosen| {
            if (!supported.contains(chosen)) continue;
            if (shown == chosen) choices.current = choices.len;
            choices.labels[choices.len] = effort(chosen);
            choices.len += 1;
        }
        return choices;
    }

    pub fn slice(self: *const EffortChoices) []const []const u8 {
        return self.labels[0..self.len];
    }

    /// The effort the person picked at `choice`; null for the model default.
    pub fn effortAt(self: *const EffortChoices, choice: usize) ?catalog.ReasoningEffort {
        if (choice == 0) return null;
        return std.meta.stringToEnum(catalog.ReasoningEffort, self.labels[choice]).?;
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

test "effort choices list the default and each supported effort, marking the one in effect" {
    const efforts = std.enums.values(catalog.ReasoningEffort);
    var supported: std.EnumSet(catalog.ReasoningEffort) = .empty;
    supported.insert(efforts[efforts.len - 1]);
    const none = EffortChoices.of(null, supported);
    try std.testing.expectEqual(@as(usize, 2), none.slice().len);
    try std.testing.expectEqualStrings(effort_default, none.slice()[0]);
    try std.testing.expectEqual(@as(?usize, 0), none.current);
    const last = EffortChoices.of(efforts[efforts.len - 1], supported);
    try std.testing.expectEqual(@as(?usize, 1), last.current);
    try std.testing.expectEqual(@as(?usize, null), EffortChoices.of(efforts[0], supported).current);
    try std.testing.expectEqual(@as(?catalog.ReasoningEffort, null), last.effortAt(0));
    try std.testing.expectEqual(@as(?catalog.ReasoningEffort, efforts[efforts.len - 1]), last.effortAt(1));
}
