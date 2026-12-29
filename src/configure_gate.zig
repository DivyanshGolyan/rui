const std = @import("std");
const Rejection = @import("configuration_admission.zig").Rejection;

pub const PresetRejection = enum { unknown_preset, preset_on_update };

pub const Facts = struct {
    import_refused: bool,
    preset: ?PresetRejection,
    require_model: bool,
    serves_provider: bool,
    reload_skills: bool,
};

pub const Gate = union(enum) {
    refuse: Rejection,
    reload,
    validate,
};

pub fn of(facts: Facts) Gate {
    if (facts.import_refused) return .{ .refuse = .session_importing };
    if (facts.preset) |code| return .{ .refuse = switch (code) {
        .unknown_preset => .unknown_preset,
        .preset_on_update => .preset_on_update,
    } };
    if (facts.require_model and !facts.serves_provider) return .{ .refuse = .model_capability_unavailable };
    if (facts.reload_skills) return .reload;
    return .validate;
}

test "a fresh Configure is refused for importing first, then for its preset, then for a model it cannot serve, and only then reloads skills or validates" {
    const Row = struct {
        import_refused: bool = false,
        preset: ?PresetRejection = null,
        require_model: bool = false,
        serves_provider: bool = true,
        reload_skills: bool = false,
        want: Gate,
    };
    for ([_]Row{
        .{ .want = .validate },
        .{ .reload_skills = true, .want = .reload },
        .{ .require_model = true, .want = .validate },
        .{ .serves_provider = false, .want = .validate },
        .{ .serves_provider = false, .reload_skills = true, .want = .reload },
        .{ .require_model = true, .serves_provider = false, .want = .{ .refuse = .model_capability_unavailable } },
        .{ .require_model = true, .serves_provider = false, .reload_skills = true, .want = .{ .refuse = .model_capability_unavailable } },
        .{ .preset = .unknown_preset, .want = .{ .refuse = .unknown_preset } },
        .{ .preset = .preset_on_update, .require_model = true, .serves_provider = false, .reload_skills = true, .want = .{ .refuse = .preset_on_update } },
        .{ .import_refused = true, .want = .{ .refuse = .session_importing } },
        .{ .import_refused = true, .preset = .unknown_preset, .require_model = true, .serves_provider = false, .reload_skills = true, .want = .{ .refuse = .session_importing } },
    }) |row| try std.testing.expectEqual(row.want, of(.{
        .import_refused = row.import_refused,
        .preset = row.preset,
        .require_model = row.require_model,
        .serves_provider = row.serves_provider,
        .reload_skills = row.reload_skills,
    }));
}
