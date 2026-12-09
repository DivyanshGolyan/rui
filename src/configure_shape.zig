const std = @import("std");
const command_input = @import("command_input.zig");
const Rejection = @import("configuration_admission.zig").Rejection;
const PermissionMode = @import("cli_value.zig").PermissionMode;
const session_id = @import("session_id.zig");
const Model = command_input.OptionalBounded(@import("model_capability.zig").max_model_bytes);

pub const Shape = struct {
    session: []const u8,
    preferences: bool,
    permission_mode: *const command_input.OptionalBounded(16),
    model: *const Model,
};

pub fn targetRejection(session: []const u8) ?Rejection {
    return if (session.len != 0 and !session_id.valid(session)) .invalid_session_reference else null;
}

pub fn shapeRejection(shape: Shape) ?Rejection {
    if (targetRejection(shape.session)) |rejection| return rejection;
    if (shape.session.len != 0 and shape.preferences) return .preferences_on_update;
    if (shape.permission_mode.state == .value and std.meta.stringToEnum(PermissionMode, shape.permission_mode.value.slice()) == null) return .unsupported_permission_mode;
    return modelRejection(shape.model);
}

pub fn modelRejection(model: *const Model) ?Rejection {
    return switch (model.state) {
        .omitted => null,
        .explicit_null => .invalid_model,
        .value => if (model.value.len == 0) .invalid_model else null,
    };
}

pub const Target = struct { creating: bool, found: bool, parent: bool };

pub fn targetSessionRejection(target: Target) ?Rejection {
    if (!target.creating and !target.found) return .unknown_session;
    if (!target.creating and target.parent) return .parent_on_update;
    return null;
}

pub fn laneToCheck(creating: bool, parent_lane: []const u8, app_lane: ?[]const u8) ?[]const u8 {
    if (!creating) return app_lane;
    return if (parent_lane.len != 0) parent_lane else null;
}

test "a configure request's shape is refused at its first wrong field, in order" {
    const Mode = command_input.OptionalBounded(16);
    const Case = struct { session: []const u8 = "", preferences: bool = false, mode: ?[]const u8 = null, model: command_input.FieldState = .omitted, model_text: []const u8 = "", rejection: ?Rejection };
    const cases = [_]Case{
        .{ .rejection = null },
        .{ .session = "k7m2qx", .rejection = null },
        .{ .session = "K7m2qx", .rejection = .invalid_session_reference },
        .{ .session = "old/name", .rejection = .invalid_session_reference },
        .{ .session = "k7m2qi", .rejection = .invalid_session_reference },
        .{ .session = "k7\x00qx", .rejection = .invalid_session_reference },
        .{ .session = "k7m2qxx", .rejection = .invalid_session_reference },
        .{ .session = "K7m2qx", .preferences = true, .mode = "wide", .model = .explicit_null, .rejection = .invalid_session_reference },
        .{ .preferences = true, .rejection = null },
        .{ .session = "k7m2qx", .preferences = true, .rejection = .preferences_on_update },
        .{ .session = "k7m2qx", .preferences = true, .mode = "wide", .model = .explicit_null, .rejection = .preferences_on_update },
        .{ .mode = "ask", .rejection = null },
        .{ .mode = "bypass", .rejection = null },
        .{ .mode = "", .rejection = .unsupported_permission_mode },
        .{ .mode = "Ask", .rejection = .unsupported_permission_mode },
        .{ .mode = "wide", .model = .explicit_null, .rejection = .unsupported_permission_mode },
        .{ .model = .explicit_null, .rejection = .invalid_model },
        .{ .model = .value, .model_text = "", .rejection = .invalid_model },
        .{ .model = .value, .model_text = "model-a", .rejection = null },
        .{ .session = "k7m2qx", .mode = "ask", .model = .value, .model_text = "model-a", .rejection = null },
    };
    for (cases) |case| {
        var mode: Mode = .{};
        if (case.mode) |text| {
            mode.state = .value;
            try mode.value.set(text);
        }
        var model: Model = .{ .state = case.model };
        try model.value.set(case.model_text);
        const shape: Shape = .{ .session = case.session, .preferences = case.preferences, .permission_mode = &mode, .model = &model };
        try std.testing.expectEqual(case.rejection, shapeRejection(shape));
        try std.testing.expectEqual(if (case.rejection == .invalid_session_reference) case.rejection else null, targetRejection(case.session));
    }
}

test "an update names a found Session and no parent, and a creation queues its parent's lane" {
    for ([_]bool{ false, true }) |creating| for ([_]bool{ false, true }) |found| for ([_]bool{ false, true }) |parent| {
        const expected: ?Rejection = if (!creating and !found) .unknown_session else if (!creating and parent) .parent_on_update else null;
        try std.testing.expectEqual(expected, targetSessionRejection(.{ .creating = creating, .found = found, .parent = parent }));
    };
    const cases = [_]struct { creating: bool, parent_lane: []const u8, app_lane: ?[]const u8, lane: ?[]const u8 }{
        .{ .creating = true, .parent_lane = "", .app_lane = null, .lane = null },
        .{ .creating = true, .parent_lane = "", .app_lane = "own", .lane = null },
        .{ .creating = true, .parent_lane = "parent", .app_lane = null, .lane = "parent" },
        .{ .creating = true, .parent_lane = "parent", .app_lane = "own", .lane = "parent" },
        .{ .creating = false, .parent_lane = "", .app_lane = null, .lane = null },
        .{ .creating = false, .parent_lane = "parent", .app_lane = null, .lane = null },
        .{ .creating = false, .parent_lane = "", .app_lane = "own", .lane = "own" },
        .{ .creating = false, .parent_lane = "parent", .app_lane = "own", .lane = "own" },
    };
    for (cases) |case| {
        const lane = laneToCheck(case.creating, case.parent_lane, case.app_lane);
        if (case.lane) |expected| try std.testing.expectEqualStrings(expected, lane.?) else try std.testing.expectEqual(@as(?[]const u8, null), lane);
    }
}
