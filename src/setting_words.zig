const std = @import("std");
const catalog = @import("model_catalog.zig");
const model_effort = @import("model_effort.zig");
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
    picks: [capacity]Pick = undefined,
    len: usize = 0,
    current: ?usize = null,

    const Pick = union(enum) { choose: ?catalog.ReasoningEffort, new_session };
    const capacity = std.enums.values(catalog.ReasoningEffort).len + 1;

    pub fn of(shown: ?catalog.ReasoningEffort, model: []const u8, offered: catalog.Efforts, saved: ?model_effort.Selection) EffortChoices {
        var choices: EffortChoices = .{};
        if (saved) |current| if (current == .session_fixed) {
            choices.add(current.session_fixed, current.session_fixed, .fixed);
            return choices;
        };
        choices.add(null, shown, .choose);
        var supported = offered.iterator();
        while (supported.next()) |chosen| {
            const blocked = if (saved) |current| !current.canChangeTo(.of(model, chosen)) else false;
            choices.add(chosen, shown, if (blocked) .new_session else .choose);
        }
        return choices;
    }

    fn add(self: *EffortChoices, chosen: ?catalog.ReasoningEffort, shown: ?catalog.ReasoningEffort, action: enum { choose, new_session, fixed }) void {
        if (shown == chosen) self.current = self.len;
        self.picks[self.len] = if (action == .choose) .{ .choose = chosen } else .new_session;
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

    pub fn replace(self: *EffortChoices, next: EffortChoices) bool {
        if (self.current == next.current and self.len == next.len) {
            for (self.slice(), next.slice()) |before, after| {
                if (!std.mem.eql(u8, before, after)) break;
            } else return false;
        }
        self.* = next;
        return true;
    }

    pub fn slice(self: *const EffortChoices) []const []const u8 {
        return self.labels[0..self.len];
    }

    pub fn pick(self: *const EffortChoices, choice: usize) Pick {
        return self.picks[choice];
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
    const codex = model_effort.offered(@import("model_capability.zig").default_facts, .ofProvider(.codex), model);
    const draft = EffortChoices.of(null, model, codex, null);
    try std.testing.expectEqualStrings(effort_default, draft.slice()[draft.current.?]);
    try std.testing.expectEqual(@as(?catalog.ReasoningEffort, null), draft.pick(0).choose);
    try std.testing.expectEqualStrings("persistent", draft.slice()[draft.len - 1]);
    try std.testing.expect(draft.pick(draft.len - 1).choose == .persistent);
    const regular = EffortChoices.of(.high, model, codex, .of(model, .high));
    try std.testing.expectEqual(catalog.ReasoningEffort.high, regular.pick(regular.current.?).choose.?);
    try std.testing.expectEqualStrings("persistent · new conversation", regular.slice()[regular.len - 1]);
    try std.testing.expect(regular.pick(regular.len - 1) == .new_session);
    const fixed = EffortChoices.of(null, model, codex, .of(model, .persistent));
    try std.testing.expectEqual(@as(usize, 1), fixed.len);
    try std.testing.expect(fixed.pick(fixed.current.?) == .new_session);
    const browser = EffortChoices.of(.persistent, model, model_effort.offered(@import("model_capability.zig").default_facts, .ofProvider(.chatgpt), model), null);
    try std.testing.expect(browser.pick(browser.current.?).choose == .persistent);
}
