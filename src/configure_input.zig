const std = @import("std");
const ReasoningEffort = @import("model_catalog.zig").ReasoningEffort;
const PermissionMode = @import("cli_value.zig").PermissionMode;
const cli_args = @import("cli_args.zig");

pub const OptionalText = struct {
    present: bool = false,
    value: []const u8 = "",
};

pub const OptionalPolicy = struct {
    present: bool = false,
    value: ?[]const u8 = null,
};

pub const OptionalFile = struct {
    state: enum { omitted, value, explicit_null } = .omitted,
    path: []const u8 = "",
};

pub const ToolInput = union(enum) {
    cli: []const u8,
    names: []const []const u8,
};

pub const ConfigureInput = struct {
    store: []const u8,
    session: union(enum) {
        named: []const u8,
        create,
    },
    parent: OptionalText = .{},
    preset: OptionalText = .{},
    require_model: bool = false,
    reload_skills: bool = false,
    workspace: OptionalText = .{},
    provider: OptionalText = .{},
    model: OptionalText = .{},
    instructions: OptionalFile = .{},
    tools: ?ToolInput = null,
    loaded_tools: ?ToolInput = null,
    permission_mode: OptionalText = .{},
    output_schema: OptionalFile = .{},
    compaction_trigger: OptionalPolicy = .{},
    output_reservation: OptionalPolicy = .{},
    reasoning_effort: OptionalPolicy = .{},
    label: OptionalPolicy = .{},
    compaction_instructions: OptionalFile = .{},
    preferences: Preferences = .{},

    pub const Preferences = struct {
        reasoning_effort: ?ReasoningEffort = null,
        permission_mode: ?PermissionMode = null,
    };

    pub const Creation = struct {
        provider: ?[]const u8,
        model: ?[]const u8,
        binding: bool,
        preferences: bool,
        saved_effort: bool,
        workspace_from_cwd: bool,

        pub fn savedEffort(self: Creation, saved: ?ReasoningEffort) ?ReasoningEffort {
            return if (self.saved_effort) saved else null;
        }
    };

    pub fn creation(self: ConfigureInput) ?Creation {
        if (self.session != .create or self.preset.present) return null;
        const binding = !self.parent.present or !self.model.present;
        const binding_preferences = binding and (!self.provider.present or !self.model.present);
        const saved_effort = !self.reasoning_effort.present;
        return .{
            .provider = if (self.provider.present) self.provider.value else null,
            .model = if (self.model.present) self.model.value else null,
            .binding = binding,
            .preferences = binding_preferences or saved_effort or !self.permission_mode.present,
            .saved_effort = saved_effort,
            .workspace_from_cwd = !self.parent.present and !self.workspace.present,
        };
    }

    pub fn bind(self: *ConfigureInput, provider: []const u8, model: []const u8) void {
        self.model = .{ .present = true, .value = model };
        if (!self.parent.present) self.provider = .{ .present = true, .value = provider };
    }

    pub fn applySavedCreation(self: *ConfigureInput, saved_effort: ?ReasoningEffort, saved_permission: ?PermissionMode) void {
        self.preferences = .{ .reasoning_effort = saved_effort, .permission_mode = saved_permission };
    }
};

pub fn fromArguments(parsed: *const cli_args.Parsed, named: ?[]const u8) error{InvalidArguments}!ConfigureInput {
    const reload_skills = parsed.has("reload-skills");
    if (reload_skills and named == null) return error.InvalidArguments;
    if (named != null and named.?.len == 0) return error.InvalidArguments;
    return .{
        .store = "",
        .session = if (named) |reference| .{ .named = reference } else .create,
        .reload_skills = reload_skills,
        .parent = given(parsed.get("parent")),
        .preset = given(parsed.get("preset")),
        .provider = given(parsed.get("connection")),
        .model = given(parsed.get("model")),
        .workspace = given(parsed.get("workspace")),
        .tools = if (parsed.get("tools")) |text| .{ .cli = text } else null,
        .loaded_tools = if (parsed.get("loaded-tools")) |text| .{ .cli = text } else null,
        .permission_mode = given(parsed.get("permission-mode")),
        .output_schema = if (parsed.has("text-output")) .{ .state = .explicit_null } else .{},
        .compaction_trigger = if (parsed.get("compaction-trigger")) |text| policy(text) else .{},
        .output_reservation = if (parsed.get("output-reservation")) |text| policy(text) else .{},
        .reasoning_effort = if (parsed.get("reasoning-effort")) |text| policy(text) else .{},
    };
}

fn given(text: ?[]const u8) OptionalText {
    return if (text) |value| .{ .present = true, .value = value } else .{};
}

fn parseConfigure(storage: []u8, args: []const []const u8) !cli_args.Parsed {
    var fixed = std.heap.FixedBufferAllocator.init(storage);
    var refusal: cli_args.Refusal = undefined;
    return cli_args.Command.session_configure.definition().parse(args, fixed.allocator(), &refusal);
}

test "configure options name the request, and a reload or an empty name needs a named Session" {
    const Row = struct { args: []const []const u8, named: ?[]const u8, want: error{InvalidArguments}!ConfigureInput };
    for ([_]Row{
        .{ .args = &.{}, .named = null, .want = .{ .store = "", .session = .create } },
        .{ .args = &.{}, .named = "k7m2qx", .want = .{ .store = "", .session = .{ .named = "k7m2qx" } } },
        .{ .args = &.{}, .named = "", .want = error.InvalidArguments },
        .{ .args = &.{"--reload-skills"}, .named = null, .want = error.InvalidArguments },
        .{ .args = &.{"--reload-skills"}, .named = "k7m2qx", .want = .{ .store = "", .session = .{ .named = "k7m2qx" }, .reload_skills = true } },
        .{ .args = &.{ "--parent", "p1q2r3" }, .named = null, .want = .{ .store = "", .session = .create, .parent = .{ .present = true, .value = "p1q2r3" } } },
        .{ .args = &.{ "--preset", "review" }, .named = null, .want = .{ .store = "", .session = .create, .preset = .{ .present = true, .value = "review" } } },
        .{ .args = &.{ "--connection", "work", "--model", "gpt-5" }, .named = null, .want = .{ .store = "", .session = .create, .provider = .{ .present = true, .value = "work" }, .model = .{ .present = true, .value = "gpt-5" } } },
        .{ .args = &.{ "--workspace", "/w" }, .named = null, .want = .{ .store = "", .session = .create, .workspace = .{ .present = true, .value = "/w" } } },
        .{ .args = &.{ "--tools", "bash", "--loaded-tools", "none" }, .named = null, .want = .{ .store = "", .session = .create, .tools = .{ .cli = "bash" }, .loaded_tools = .{ .cli = "none" } } },
        .{ .args = &.{ "--permission-mode", "ask" }, .named = null, .want = .{ .store = "", .session = .create, .permission_mode = .{ .present = true, .value = "ask" } } },
        .{ .args = &.{"--text-output"}, .named = null, .want = .{ .store = "", .session = .create, .output_schema = .{ .state = .explicit_null } } },
        .{ .args = &.{ "--compaction-trigger", "default", "--output-reservation", "4096", "--reasoning-effort", "high" }, .named = null, .want = .{ .store = "", .session = .create, .compaction_trigger = .{ .present = true, .value = null }, .output_reservation = .{ .present = true, .value = "4096" }, .reasoning_effort = .{ .present = true, .value = "high" } } },
    }) |row| {
        var storage: [4096]u8 = undefined;
        const parsed = try parseConfigure(&storage, row.args);
        try std.testing.expectEqualDeep(row.want, fromArguments(&parsed, row.named));
    }
}

pub fn policy(text: []const u8) OptionalPolicy {
    return .{ .present = true, .value = if (std.mem.eql(u8, text, "default")) null else text };
}

test "a policy argument resets with default and keeps any other spelling" {
    const reset = policy("default");
    try std.testing.expect(reset.present and reset.value == null);
    try std.testing.expectEqualStrings("00042", policy("00042").value.?);
    try std.testing.expectEqualStrings("Default", policy("Default").value.?);
}

fn expectPolicy(expected: OptionalPolicy, actual: OptionalPolicy) !void {
    try std.testing.expectEqual(expected.present, actual.present);
    try std.testing.expectEqual(expected.value != null, actual.value != null);
    if (expected.value) |value| try std.testing.expectEqualStrings(value, actual.value.?);
}

fn expectNames(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try std.testing.expectEqualStrings(want, got);
}

fn checkCreationCombinations() !void {
    for (0..16) |mask| {
        for (0..3) |effort_state| {
            for (0..3) |compact_state| {
                for ([_]?ReasoningEffort{ null, .high }) |saved_effort| {
                    for ([_]?PermissionMode{ null, .ask, .bypass }) |saved_permission| {
                        const effort: OptionalPolicy = switch (effort_state) {
                            0 => .{},
                            1 => policy("max"),
                            else => policy("default"),
                        };
                        const compact: OptionalPolicy = switch (compact_state) {
                            0 => .{},
                            1 => policy("00042"),
                            else => policy("default"),
                        };
                        var input: ConfigureInput = .{
                            .store = "/store",
                            .session = .create,
                            .parent = if (mask & 8 != 0) .{ .present = true, .value = "k7m2qx" } else .{},
                            .tools = if (mask & 1 != 0) .{ .names = &.{} } else null,
                            .loaded_tools = if (mask & 2 != 0) .{ .names = &.{"none"} } else null,
                            .permission_mode = if (mask & 4 != 0) .{ .present = true, .value = "bypass" } else .{},
                            .reasoning_effort = effort,
                            .compaction_trigger = compact,
                        };
                        input.applySavedCreation(saved_effort, saved_permission);
                        try std.testing.expectEqual(mask & 1 != 0, input.tools != null);
                        if (input.tools) |tools| try std.testing.expectEqual(@as(usize, 0), tools.names.len);
                        try std.testing.expectEqual(mask & 2 != 0, input.loaded_tools != null);
                        if (input.loaded_tools) |tools| try std.testing.expectEqualStrings("none", tools.names[0]);
                        try std.testing.expectEqual(mask & 4 != 0, input.permission_mode.present);
                        try expectPolicy(effort, input.reasoning_effort);
                        try std.testing.expectEqual(saved_effort, input.preferences.reasoning_effort);
                        try std.testing.expectEqual(saved_permission, input.preferences.permission_mode);
                        try expectPolicy(compact, input.compaction_trigger);
                        try std.testing.expect(!input.provider.present and !input.model.present and !input.workspace.present);
                        try std.testing.expectEqual(mask & 8 != 0, input.parent.present);
                    }
                }
            }
        }
    }
}

fn checkSavedEffort() !void {
    var input: ConfigureInput = .{ .store = "", .session = .create };
    input.applySavedCreation(.max, .ask);
    try std.testing.expectEqual(@as(?ReasoningEffort, .max), input.preferences.reasoning_effort);
    try std.testing.expectEqual(@as(?PermissionMode, .ask), input.preferences.permission_mode);
    try std.testing.expect(!input.reasoning_effort.present and !input.permission_mode.present);
}

test "a fresh unpreset Session reads its binding, saved preferences and workspace only for what the command omits" {
    const Creation = ConfigureInput.Creation;
    const Row = struct { input: ConfigureInput, want: ?Creation };
    const parent: OptionalText = .{ .present = true, .value = "k7m2qx" };
    const model: OptionalText = .{ .present = true, .value = "unlisted-model" };
    const provider: OptionalText = .{ .present = true, .value = "openai" };
    const ask: OptionalText = .{ .present = true, .value = "ask" };
    const workspace: OptionalText = .{ .present = true, .value = "/work" };
    for ([_]Row{
        .{ .input = .{ .store = "/store", .session = .{ .named = "k7m2qx" } }, .want = null },
        .{ .input = .{ .store = "/store", .session = .create, .preset = .{ .present = true, .value = "review" } }, .want = null },
        .{ .input = .{ .store = "/store", .session = .create }, .want = .{ .provider = null, .model = null, .binding = true, .preferences = true, .saved_effort = true, .workspace_from_cwd = true } },
        .{ .input = .{ .store = "/store", .session = .create, .parent = parent, .model = model, .permission_mode = ask, .reasoning_effort = policy("high") }, .want = .{ .provider = null, .model = "unlisted-model", .binding = false, .preferences = false, .saved_effort = false, .workspace_from_cwd = false } },
        .{ .input = .{ .store = "/store", .session = .create, .parent = parent, .model = model, .permission_mode = ask }, .want = .{ .provider = null, .model = "unlisted-model", .binding = false, .preferences = true, .saved_effort = true, .workspace_from_cwd = false } },
        .{ .input = .{ .store = "/store", .session = .create, .parent = parent, .model = model, .reasoning_effort = policy("default") }, .want = .{ .provider = null, .model = "unlisted-model", .binding = false, .preferences = true, .saved_effort = false, .workspace_from_cwd = false } },
        .{ .input = .{ .store = "/store", .session = .create, .parent = parent, .permission_mode = ask, .reasoning_effort = policy("default") }, .want = .{ .provider = null, .model = null, .binding = true, .preferences = true, .saved_effort = false, .workspace_from_cwd = false } },
        .{ .input = .{ .store = "/store", .session = .create, .provider = provider, .model = model, .permission_mode = ask, .reasoning_effort = policy("max") }, .want = .{ .provider = "openai", .model = "unlisted-model", .binding = true, .preferences = false, .saved_effort = false, .workspace_from_cwd = true } },
        .{ .input = .{ .store = "/store", .session = .create, .provider = provider, .permission_mode = ask, .reasoning_effort = policy("max") }, .want = .{ .provider = "openai", .model = null, .binding = true, .preferences = true, .saved_effort = false, .workspace_from_cwd = true } },
        .{ .input = .{ .store = "/store", .session = .create, .workspace = workspace, .model = model, .provider = provider, .permission_mode = ask, .reasoning_effort = policy("max") }, .want = .{ .provider = "openai", .model = "unlisted-model", .binding = true, .preferences = false, .saved_effort = false, .workspace_from_cwd = false } },
    }) |row| try std.testing.expectEqualDeep(row.want, row.input.creation());
    const saved: Creation = .{ .provider = null, .model = null, .binding = false, .preferences = true, .saved_effort = true, .workspace_from_cwd = false };
    var stated = saved;
    stated.saved_effort = false;
    try std.testing.expectEqual(@as(?ReasoningEffort, .high), saved.savedEffort(.high));
    try std.testing.expectEqual(@as(?ReasoningEffort, null), saved.savedEffort(null));
    try std.testing.expectEqual(@as(?ReasoningEffort, null), stated.savedEffort(.high));
}

test "a resolved binding sets the model, and the connection unless a parent supplies it" {
    var fresh: ConfigureInput = .{ .store = "/store", .session = .create, .provider = .{ .present = true, .value = "codex" } };
    fresh.bind("openai", "gpt-5");
    try std.testing.expectEqualStrings("openai", fresh.provider.value);
    try std.testing.expectEqualStrings("gpt-5", fresh.model.value);
    var child: ConfigureInput = .{ .store = "/store", .session = .create, .parent = .{ .present = true, .value = "k7m2qx" } };
    child.bind("openai", "gpt-5");
    try std.testing.expect(!child.provider.present);
    try std.testing.expectEqualStrings("gpt-5", child.model.value);
}

fn checkToolIntent() !void {
    for ([_][]const u8{ "", "none", "bash", "find_tools" }) |allowed| {
        for ([_]?[]const u8{ null, "", "none", "find_tools" }) |loaded| {
            var input: ConfigureInput = .{ .store = "", .session = .create, .tools = .{ .cli = allowed }, .loaded_tools = if (loaded) |text| .{ .cli = text } else null };
            input.applySavedCreation(null, null);
            try std.testing.expectEqualStrings(allowed, input.tools.?.cli);
            if (loaded) |text| try std.testing.expectEqualStrings(text, input.loaded_tools.?.cli) else try std.testing.expect(input.loaded_tools == null);
        }
    }
    for ([_][]const []const u8{ &.{}, &.{"none"}, &.{ "bash", "mcp/arbitrary" } }) |names| {
        var input: ConfigureInput = .{ .store = "", .session = .create, .tools = .{ .names = names }, .loaded_tools = .{ .names = names } };
        input.applySavedCreation(null, null);
        try expectNames(names, input.tools.?.names);
        try expectNames(names, input.loaded_tools.?.names);
    }
    var loaded_only: ConfigureInput = .{ .store = "", .session = .create, .loaded_tools = .{ .cli = "find_tools" } };
    loaded_only.applySavedCreation(null, null);
    try std.testing.expect(loaded_only.tools == null);
    try std.testing.expectEqualStrings("find_tools", loaded_only.loaded_tools.?.cli);
}

fn checkImageToolIntent() !void {
    for ([_][]const []const u8{ &.{}, &.{"read_image"}, &.{ "bash", "read_image" } }) |allowed| {
        for ([_]?[]const []const u8{ null, &.{}, &.{"read_image"} }) |loaded| {
            var input: ConfigureInput = .{
                .store = "",
                .session = .create,
                .tools = .{ .names = allowed },
                .loaded_tools = if (loaded) |names| .{ .names = names } else null,
            };
            input.applySavedCreation(.max, .ask);
            try expectNames(allowed, input.tools.?.names);
            if (loaded) |names| try expectNames(names, input.loaded_tools.?.names) else try std.testing.expect(input.loaded_tools == null);
            try std.testing.expectEqual(@as(?ReasoningEffort, .max), input.preferences.reasoning_effort);
            try std.testing.expectEqual(@as(?PermissionMode, .ask), input.preferences.permission_mode);
        }
    }
}

test "CLI-29 saved creation intent" {
    try checkCreationCombinations();
    try checkSavedEffort();
    try checkToolIntent();
    try checkImageToolIntent();
}
