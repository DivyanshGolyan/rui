const std = @import("std");

pub const Rejection = enum {
    session_archiving,
    session_importing,
    invalid_session_reference,
    unknown_session,
    unsupported_permission_mode,
    unknown_connection,
    connection_unserved,
    invalid_model,
    model_not_allowed,
    model_capability_unavailable,
    invalid_output_schema,
    invalid_compaction_trigger,
    compact_at_too_large,
    invalid_output_reservation,
    unsupported_reasoning_effort,
    unknown_tool,
    mcp_server_unavailable,
    provider_tool_missing,
    loaded_tools_not_in_tools,
    loaded_tools_unreachable,
    invalid_label,
    missing_settings,
    unknown_preset,
    preset_on_update,
    parent_on_update,
    parent_provider_forbidden,
    parent_workspace_forbidden,
    tools_not_in_parent,
    permission_mode_wider_than_parent,
    invalid_workspace,
    workspace_is_immutable,
    connection_is_immutable,
    connection_wire_differs,
    model_is_immutable,
    revision_exhausted,
    skills_unavailable,
    preferences_on_update,
    invalid_app_tools,
    app_tools_too_large,
    invalid_app_tool_name,
    duplicate_app_tool_name,
    app_tool_built_in_clash,
    invalid_app_tool_policy,
    app_tools_on_child,
    invalid_metadata,
    skill_file_unavailable,
    skill_file_too_large,
    skill_text_invalid,

    pub const Target = struct {
        archiving: bool = false,
        importing_admitted: bool = true,
        served: bool = true,
    };

    pub const Facts = struct {
        valid_reference: bool,
        target: ?Target,
        require_model: bool,
    };

    pub fn of(facts: Facts) ?Rejection {
        if (!facts.valid_reference) return .invalid_session_reference;
        const target = facts.target orelse return .unknown_session;
        if (target.archiving) return .session_archiving;
        if (!target.importing_admitted) return .session_importing;
        if (facts.require_model and !target.served) return .model_capability_unavailable;
        return null;
    }
};

test "a Message to a Session is refused for a bad reference, then an unknown Session, then archiving, then importing, then a model it cannot serve" {
    const Row = struct { valid_reference: bool = true, target: ?Rejection.Target = .{}, require_model: bool = false, want: ?Rejection };
    for ([_]Row{
        .{ .want = null },
        .{ .require_model = true, .want = null },
        .{ .target = .{ .served = false }, .want = null },
        .{ .valid_reference = false, .want = .invalid_session_reference },
        .{ .valid_reference = false, .target = null, .want = .invalid_session_reference },
        .{ .valid_reference = false, .target = .{ .archiving = true, .importing_admitted = false, .served = false }, .require_model = true, .want = .invalid_session_reference },
        .{ .target = null, .want = .unknown_session },
        .{ .target = null, .require_model = true, .want = .unknown_session },
        .{ .target = .{ .archiving = true }, .want = .session_archiving },
        .{ .target = .{ .archiving = true, .importing_admitted = false, .served = false }, .require_model = true, .want = .session_archiving },
        .{ .target = .{ .importing_admitted = false }, .want = .session_importing },
        .{ .target = .{ .importing_admitted = false, .served = false }, .require_model = true, .want = .session_importing },
        .{ .target = .{ .served = false }, .require_model = true, .want = .model_capability_unavailable },
    }) |row| try std.testing.expectEqual(row.want, Rejection.of(.{ .valid_reference = row.valid_reference, .target = row.target, .require_model = row.require_model }));
}
