const std = @import("std");
const session_archive = @import("session_archive.zig");
const session_id = @import("session_id.zig");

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
};

pub const Refusal = struct { code: Rejection, diagnostic: ?[]const u8 = null };

pub const Target = struct {
    archive: session_archive.State = .active,
    served: bool = true,
    model_allowed: bool = true,
};

pub const Existing = struct {
    import_admitted: bool = true,
    target: ?Target = .{},
    skill: ?Refusal = null,
};

pub const Into = union(enum) {
    creation: struct { serves_provider: bool },
    existing: Existing,
};

pub const Facts = struct {
    session: []const u8,
    import_step: bool = false,
    require_model: bool = false,
    into: Into,
};

pub const Gate = union(enum) {
    importing_unsaved,
    refuse: Refusal,
    create,
    admit,
    restore_and_admit,
};

pub fn gate(facts: Facts) Gate {
    const existing = switch (facts.into) {
        .creation => |creation| {
            if (facts.import_step) return .importing_unsaved;
            if (facts.session.len != 0) return .{ .refuse = .{ .code = .invalid_session_reference } };
            if (facts.require_model and !creation.serves_provider) return .{ .refuse = .{ .code = .model_capability_unavailable } };
            return .create;
        },
        .existing => |existing| existing,
    };
    if (facts.import_step and !existing.import_admitted) return .importing_unsaved;
    if (!session_id.valid(facts.session)) return .{ .refuse = .{ .code = .invalid_session_reference } };
    const target = existing.target orelse return .{ .refuse = .{ .code = .unknown_session } };
    if (target.archive == .archiving) return .{ .refuse = .{ .code = .session_archiving } };
    if (!existing.import_admitted) return .{ .refuse = .{ .code = .session_importing } };
    if (facts.require_model and !target.served) return .{ .refuse = .{ .code = .model_capability_unavailable } };
    if (existing.skill) |refusal| return .{ .refuse = refusal };
    if (!target.model_allowed) return .{ .refuse = .{ .code = .model_not_allowed } };
    return if (target.archive == .archived) .restore_and_admit else .admit;
}

test "a Message is held for the import's own step first, then refused for its reference, an unknown, archiving or importing Session, a model it cannot serve, its skill and a model the connection does not allow, and admitted restoring an archived Session" {
    const valid = "abc123";
    const skill: Refusal = .{ .code = .skill_text_invalid, .diagnostic = "bad skill" };
    const Row = struct { session: []const u8 = valid, import_step: bool = false, require_model: bool = false, into: Into = .{ .existing = .{} }, want: Gate };
    for ([_]Row{
        .{ .want = .admit },
        .{ .require_model = true, .want = .admit },
        .{ .into = .{ .existing = .{ .target = .{ .served = false } } }, .want = .admit },
        .{ .import_step = true, .want = .admit },
        .{ .into = .{ .existing = .{ .target = .{ .archive = .archived } } }, .want = .restore_and_admit },
        .{ .import_step = true, .into = .{ .existing = .{ .import_admitted = false } }, .want = .importing_unsaved },
        .{ .session = "bad", .import_step = true, .into = .{ .existing = .{ .import_admitted = false, .target = null } }, .want = .importing_unsaved },
        .{ .session = "bad", .want = .{ .refuse = .{ .code = .invalid_session_reference } } },
        .{ .session = "", .want = .{ .refuse = .{ .code = .invalid_session_reference } } },
        .{ .session = "bad", .require_model = true, .into = .{ .existing = .{ .import_admitted = false, .target = .{ .archive = .archiving, .served = false, .model_allowed = false }, .skill = skill } }, .want = .{ .refuse = .{ .code = .invalid_session_reference } } },
        .{ .into = .{ .existing = .{ .target = null } }, .want = .{ .refuse = .{ .code = .unknown_session } } },
        .{ .require_model = true, .into = .{ .existing = .{ .import_admitted = false, .target = null, .skill = skill } }, .want = .{ .refuse = .{ .code = .unknown_session } } },
        .{ .into = .{ .existing = .{ .target = .{ .archive = .archiving } } }, .want = .{ .refuse = .{ .code = .session_archiving } } },
        .{ .require_model = true, .into = .{ .existing = .{ .import_admitted = false, .target = .{ .archive = .archiving, .served = false, .model_allowed = false }, .skill = skill } }, .want = .{ .refuse = .{ .code = .session_archiving } } },
        .{ .into = .{ .existing = .{ .import_admitted = false } }, .want = .{ .refuse = .{ .code = .session_importing } } },
        .{ .require_model = true, .into = .{ .existing = .{ .import_admitted = false, .target = .{ .served = false, .model_allowed = false }, .skill = skill } }, .want = .{ .refuse = .{ .code = .session_importing } } },
        .{ .require_model = true, .into = .{ .existing = .{ .target = .{ .served = false } } }, .want = .{ .refuse = .{ .code = .model_capability_unavailable } } },
        .{ .require_model = true, .into = .{ .existing = .{ .target = .{ .served = false, .model_allowed = false }, .skill = skill } }, .want = .{ .refuse = .{ .code = .model_capability_unavailable } } },
        .{ .into = .{ .existing = .{ .skill = skill } }, .want = .{ .refuse = skill } },
        .{ .into = .{ .existing = .{ .target = .{ .archive = .archived, .model_allowed = false }, .skill = skill } }, .want = .{ .refuse = skill } },
        .{ .into = .{ .existing = .{ .target = .{ .model_allowed = false } } }, .want = .{ .refuse = .{ .code = .model_not_allowed } } },
        .{ .into = .{ .existing = .{ .target = .{ .archive = .archived, .model_allowed = false } } }, .want = .{ .refuse = .{ .code = .model_not_allowed } } },
        .{ .session = "", .into = .{ .creation = .{ .serves_provider = true } }, .want = .create },
        .{ .session = "", .require_model = true, .into = .{ .creation = .{ .serves_provider = true } }, .want = .create },
        .{ .session = "", .into = .{ .creation = .{ .serves_provider = false } }, .want = .create },
        .{ .session = "", .import_step = true, .into = .{ .creation = .{ .serves_provider = true } }, .want = .importing_unsaved },
        .{ .import_step = true, .require_model = true, .into = .{ .creation = .{ .serves_provider = false } }, .want = .importing_unsaved },
        .{ .into = .{ .creation = .{ .serves_provider = true } }, .want = .{ .refuse = .{ .code = .invalid_session_reference } } },
        .{ .require_model = true, .into = .{ .creation = .{ .serves_provider = false } }, .want = .{ .refuse = .{ .code = .invalid_session_reference } } },
        .{ .session = "", .require_model = true, .into = .{ .creation = .{ .serves_provider = false } }, .want = .{ .refuse = .{ .code = .model_capability_unavailable } } },
    }) |row| try std.testing.expectEqualDeep(row.want, gate(.{ .session = row.session, .import_step = row.import_step, .require_model = row.require_model, .into = row.into }));
}
