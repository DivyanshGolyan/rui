const std = @import("std");
const session_archive = @import("session_archive.zig");
const session_id = @import("session_id.zig");
const import_hold = @import("import_hold.zig");

pub const Information = enum {
    news,
    confirmation,

    pub fn fromCommand(decided_by_receiver: bool) Information {
        return if (decided_by_receiver) .confirmation else .news;
    }

    pub fn wakes(self: Information) bool {
        return self == .news;
    }
};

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
    effort_requires_new_session,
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
    target: ?Target = .{},
    skill: ?Refusal = null,
};

pub const Into = union(enum) {
    creation: struct { serves_provider: bool },
    existing: Existing,
};

pub const Facts = struct {
    session: []const u8,
    require_model: bool = false,
    import: import_hold.Hold = .admitted,
    into: Into,
};

pub const Gate = union(enum) {
    importing_unsaved,
    refuse: Refusal,
    create,
    admit,
    restore_and_admit,
};

pub const SessionRefusal = enum {
    invalid_session_reference,
    unknown_session,
    session_archiving,
    session_importing,
};

pub const Reach = union(enum) {
    refuse: SessionRefusal,
    admit: Target,
    restore_and_admit: Target,
};

pub fn reach(session: []const u8, import_refused: bool, found: ?Target) Reach {
    if (!session_id.valid(session)) return .{ .refuse = .invalid_session_reference };
    const target = found orelse return .{ .refuse = .unknown_session };
    if (target.archive == .archiving) return .{ .refuse = .session_archiving };
    if (import_refused) return .{ .refuse = .session_importing };
    return if (target.archive == .archived) .{ .restore_and_admit = target } else .{ .admit = target };
}

pub fn gate(facts: Facts) Gate {
    if (facts.import == .unsaved) return .importing_unsaved;
    const existing = switch (facts.into) {
        .creation => |creation| {
            if (facts.session.len != 0) return .{ .refuse = .{ .code = .invalid_session_reference } };
            if (facts.require_model and !creation.serves_provider) return .{ .refuse = .{ .code = .model_capability_unavailable } };
            return .create;
        },
        .existing => |existing| existing,
    };
    const target: Target, const admitted: Gate = switch (reach(facts.session, facts.import == .refused, existing.target)) {
        .refuse => |code| return .{ .refuse = .{ .code = switch (code) {
            .invalid_session_reference => .invalid_session_reference,
            .unknown_session => .unknown_session,
            .session_archiving => .session_archiving,
            .session_importing => .session_importing,
        } } },
        .admit => |target| .{ target, .admit },
        .restore_and_admit => |target| .{ target, .restore_and_admit },
    };
    if (facts.require_model and !target.served) return .{ .refuse = .{ .code = .model_capability_unavailable } };
    if (existing.skill) |refusal| return .{ .refuse = refusal };
    if (!target.model_allowed) return .{ .refuse = .{ .code = .model_not_allowed } };
    return admitted;
}

test "a Session is reached only by a valid reference to a known Session that is not archiving and admits the command's import hold, restoring it when archived" {
    const valid = "abc123";
    const Row = struct { session: []const u8 = valid, import_refused: bool = false, found: ?Target = .{}, want: Reach };
    for ([_]Row{
        .{ .want = .{ .admit = .{} } },
        .{ .found = .{ .served = false, .model_allowed = false }, .want = .{ .admit = .{ .served = false, .model_allowed = false } } },
        .{ .found = .{ .archive = .archived }, .want = .{ .restore_and_admit = .{ .archive = .archived } } },
        .{ .session = "bad", .want = .{ .refuse = .invalid_session_reference } },
        .{ .session = "", .want = .{ .refuse = .invalid_session_reference } },
        .{ .session = "bad", .import_refused = true, .found = null, .want = .{ .refuse = .invalid_session_reference } },
        .{ .found = null, .want = .{ .refuse = .unknown_session } },
        .{ .import_refused = true, .found = null, .want = .{ .refuse = .unknown_session } },
        .{ .found = .{ .archive = .archiving }, .want = .{ .refuse = .session_archiving } },
        .{ .import_refused = true, .found = .{ .archive = .archiving }, .want = .{ .refuse = .session_archiving } },
        .{ .import_refused = true, .want = .{ .refuse = .session_importing } },
        .{ .import_refused = true, .found = .{ .archive = .archived }, .want = .{ .refuse = .session_importing } },
    }) |row| try std.testing.expectEqualDeep(row.want, reach(row.session, row.import_refused, row.found));
}

test "a Message is held for the import's own step first, then refused for its reference, an unknown, archiving or importing Session, a model it cannot serve, its skill and a model the connection does not allow, and admitted restoring an archived Session" {
    const valid = "abc123";
    const skill: Refusal = .{ .code = .skill_text_invalid, .diagnostic = "bad skill" };
    const Row = struct { session: []const u8 = valid, require_model: bool = false, import: import_hold.Hold = .admitted, into: Into = .{ .existing = .{} }, want: Gate };
    for ([_]Row{
        .{ .want = .admit },
        .{ .require_model = true, .want = .admit },
        .{ .into = .{ .existing = .{ .target = .{ .served = false } } }, .want = .admit },
        .{ .into = .{ .existing = .{ .target = .{ .archive = .archived } } }, .want = .restore_and_admit },
        .{ .import = .unsaved, .want = .importing_unsaved },
        .{ .session = "bad", .require_model = true, .import = .unsaved, .into = .{ .existing = .{ .target = .{ .archive = .archiving, .served = false, .model_allowed = false }, .skill = skill } }, .want = .importing_unsaved },
        .{ .session = "bad", .import = .unsaved, .into = .{ .existing = .{ .target = null } }, .want = .importing_unsaved },
        .{ .session = "bad", .want = .{ .refuse = .{ .code = .invalid_session_reference } } },
        .{ .session = "", .want = .{ .refuse = .{ .code = .invalid_session_reference } } },
        .{ .session = "bad", .require_model = true, .import = .refused, .into = .{ .existing = .{ .target = .{ .archive = .archiving, .served = false, .model_allowed = false }, .skill = skill } }, .want = .{ .refuse = .{ .code = .invalid_session_reference } } },
        .{ .into = .{ .existing = .{ .target = null } }, .want = .{ .refuse = .{ .code = .unknown_session } } },
        .{ .require_model = true, .import = .refused, .into = .{ .existing = .{ .target = null, .skill = skill } }, .want = .{ .refuse = .{ .code = .unknown_session } } },
        .{ .into = .{ .existing = .{ .target = .{ .archive = .archiving } } }, .want = .{ .refuse = .{ .code = .session_archiving } } },
        .{ .require_model = true, .import = .refused, .into = .{ .existing = .{ .target = .{ .archive = .archiving, .served = false, .model_allowed = false }, .skill = skill } }, .want = .{ .refuse = .{ .code = .session_archiving } } },
        .{ .import = .refused, .want = .{ .refuse = .{ .code = .session_importing } } },
        .{ .require_model = true, .import = .refused, .into = .{ .existing = .{ .target = .{ .served = false, .model_allowed = false }, .skill = skill } }, .want = .{ .refuse = .{ .code = .session_importing } } },
        .{ .require_model = true, .into = .{ .existing = .{ .target = .{ .served = false } } }, .want = .{ .refuse = .{ .code = .model_capability_unavailable } } },
        .{ .require_model = true, .into = .{ .existing = .{ .target = .{ .served = false, .model_allowed = false }, .skill = skill } }, .want = .{ .refuse = .{ .code = .model_capability_unavailable } } },
        .{ .into = .{ .existing = .{ .skill = skill } }, .want = .{ .refuse = skill } },
        .{ .into = .{ .existing = .{ .target = .{ .archive = .archived, .model_allowed = false }, .skill = skill } }, .want = .{ .refuse = skill } },
        .{ .into = .{ .existing = .{ .target = .{ .model_allowed = false } } }, .want = .{ .refuse = .{ .code = .model_not_allowed } } },
        .{ .into = .{ .existing = .{ .target = .{ .archive = .archived, .model_allowed = false } } }, .want = .{ .refuse = .{ .code = .model_not_allowed } } },
        .{ .session = "", .into = .{ .creation = .{ .serves_provider = true } }, .want = .create },
        .{ .session = "", .require_model = true, .into = .{ .creation = .{ .serves_provider = true } }, .want = .create },
        .{ .session = "", .into = .{ .creation = .{ .serves_provider = false } }, .want = .create },
        .{ .session = "", .import = .unsaved, .into = .{ .creation = .{ .serves_provider = true } }, .want = .importing_unsaved },
        .{ .require_model = true, .import = .unsaved, .into = .{ .creation = .{ .serves_provider = false } }, .want = .importing_unsaved },
        .{ .into = .{ .creation = .{ .serves_provider = true } }, .want = .{ .refuse = .{ .code = .invalid_session_reference } } },
        .{ .require_model = true, .into = .{ .creation = .{ .serves_provider = false } }, .want = .{ .refuse = .{ .code = .invalid_session_reference } } },
        .{ .session = "", .require_model = true, .into = .{ .creation = .{ .serves_provider = false } }, .want = .{ .refuse = .{ .code = .model_capability_unavailable } } },
    }) |row| try std.testing.expectEqualDeep(row.want, gate(.{ .session = row.session, .require_model = row.require_model, .import = row.import, .into = row.into }));
}
