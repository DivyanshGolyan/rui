pub const Rejection = enum {
    invalid_session_reference,
    unknown_session,
    session_importing,
    unsupported_permission_mode,
    unknown_connection,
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
    settings_on_reload,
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
    app_tool_host_clash,
    invalid_app_tool_policy,
    app_tools_on_child,
    invalid_metadata,
    connection_unserved,
};

const std = @import("std");
const tool = @import("built_in_tool.zig");
const command_input = @import("command_input.zig");
const connection = @import("connection.zig");
const provider_name = @import("provider_name.zig");
const provider_route = @import("provider_route.zig");
const required_settings = @import("required_settings.zig");
const tool_record = @import("tool_record.zig");
const ToolsField = command_input.ToolsField;

pub const TokenError = error{InvalidTokenHeuristic};

pub fn tokenCount(text: []const u8, allow_zero: bool) TokenError!u64 {
    const value = std.fmt.parseInt(u64, text, 10) catch return error.InvalidTokenHeuristic;
    if (!allow_zero and value == 0) return error.InvalidTokenHeuristic;
    for (text) |byte| if (byte < '0' or byte > '9') return error.InvalidTokenHeuristic;
    return value;
}

pub fn configurationTokens(field: anytype, previous: ?u64, allow_zero: bool) TokenError!?u64 {
    if (field.state == .omitted) return previous;
    if (field.state == .explicit_null) return null;
    if (field.state != .value) return error.InvalidTokenHeuristic;
    const value = try tokenCount(field.value.slice(), allow_zero);
    if (value > std.math.maxInt(i64)) return error.InvalidTokenHeuristic;
    return value;
}

pub const SavedConnection = struct { provider: connection.Name, model: []const u8, codec: provider_name.Codec };

pub const Destination = struct {
    provider: connection.Name,
    model: []const u8,
    codec: provider_name.Codec,
    binding: @import("model_binding.zig").Binding,
    change: enum { created, unchanged, model, connection },

    pub fn runsTool(self: *const Destination, name: []const u8) bool {
        return self.binding.runsTool(self.codec, name);
    }

    pub fn toolsRejection(self: *const Destination, host_tool_set: *const tool_record.HostToolSet, tools: *const ToolsField) ?Rejection {
        var names = tools.iterator();
        while (names.next()) |name| {
            const owner = switch (host_tool_set.resolve(name)) {
                .found => |index| host_tool_set.records[index].owner,
                .matched => |hit| hit.owner,
                .app => continue,
                .unknown_tool => return .unknown_tool,
                .mcp_server_unavailable => return .mcp_server_unavailable,
            };
            if (owner == .provider and !self.runsTool(name)) return .provider_tool_missing;
        }
        return null;
    }
};

pub const WorkspaceCheck = enum { keep, adopt_inherited, adopt_requested, compare };

pub fn workspaceCheck(creating: bool, inherits_parent: bool, requested: command_input.FieldState, saved: bool) WorkspaceCheck {
    if (creating and inherits_parent) return .adopt_inherited;
    if (requested != .value) return .keep;
    return if (saved) .compare else .adopt_requested;
}

pub const Basis = union(enum) {
    saved: SavedConnection,
    created: connection.Name,
};

pub const Creation = struct {
    saved: ?SavedConnection,
    provider: *const command_input.OptionalBounded(command_input.max_connection_bytes),
    model: bool,
    workspace: bool,
    parent: ?connection.Name,
};

pub const BasisCheck = union(enum) {
    basis: Basis,
    missing: required_settings.Missing,
    rejected: Rejection,
};

pub fn connectionBasis(creation: Creation, served: *const provider_route.Served) BasisCheck {
    if (creation.saved) |saved| return .{ .basis = .{ .saved = saved } };
    const explicit: ?connection.Name = if (creation.provider.state == .value)
        connection.Name.parse(creation.provider.value.slice()) orelse return .{ .rejected = .unknown_connection }
    else
        null;
    if (explicit) |name| if (served.protocols(name.slice()).formats == null) return .{ .rejected = .connection_unserved };
    return switch (required_settings.check(.{
        .model = creation.model,
        .workspace = creation.workspace,
        .parent = creation.parent != null,
        .provider = explicit orelse creation.parent,
        .served = served,
    })) {
        .missing => |missing| .{ .missing = missing },
        .complete => |complete| .{ .basis = .{ .created = complete.provider } },
    };
}

pub const ProviderRequest = struct {
    compaction_trigger: *const command_input.OptionalBounded(20),
    output_reservation: *const command_input.OptionalBounded(20),
    provider: *const command_input.OptionalBounded(command_input.max_connection_bytes),
    model: []const u8,
    effort: ?@import("model_catalog.zig").ReasoningEffort,
};

pub const ProviderChoice = union(enum) {
    rejected: Rejection,
    chosen: Destination,
};

pub fn chooseProvider(
    requested: ProviderRequest,
    basis: Basis,
    served: *const provider_route.Served,
) ProviderChoice {
    if (requested.compaction_trigger.state == .value) _ = tokenCount(requested.compaction_trigger.value.slice(), false) catch return .{ .rejected = .invalid_compaction_trigger };
    _ = configurationTokens(requested.output_reservation, null, true) catch return .{ .rejected = .invalid_output_reservation };
    const provider = if (requested.provider.state == .value)
        connection.Name.parse(requested.provider.value.slice()) orelse return .{ .rejected = .unknown_connection }
    else switch (basis) {
        .saved => |saved| saved.provider,
        .created => |created| created,
    };
    const protocols = served.protocols(provider.slice());
    const change: @FieldType(Destination, "change") = switch (basis) {
        .created => .created,
        .saved => |saved| if (!provider.eql(saved.provider)) .connection else if (!std.mem.eql(u8, requested.model, saved.model)) .model else .unchanged,
    };
    const codec = chosen: {
        if (basis == .saved) {
            const saved = basis.saved.codec;
            if (change == .connection and protocols.formats == null) return .{ .rejected = .connection_unserved };
            if (!protocols.servesSaved(saved)) return .{ .rejected = .connection_wire_differs };
            if (change == .unchanged) break :chosen saved;
        }
        const selected = protocols.creation(requested.model, requested.effort) orelse return .{ .rejected = .connection_unserved };
        if (basis == .saved and basis.saved.codec.clientClock()) {
            const saved = basis.saved.codec;
            if (connection.codecFamily(selected) != connection.codecFamily(saved)) return .{ .rejected = .connection_wire_differs };
            break :chosen saved;
        }
        if (basis == .saved and selected.clientClock()) return .{ .rejected = .effort_requires_new_session };
        break :chosen selected;
    };
    const binding = served.binding(provider.slice());
    if (!binding.allowsModel(requested.model)) return .{ .rejected = .model_not_allowed };
    return .{ .chosen = .{ .provider = provider, .model = requested.model, .codec = codec, .binding = binding, .change = change } };
}

pub const ToolEdit = struct {
    allowed: ToolsField = .{ .state = .value },
    loaded: ToolsField = .{ .state = .value },

    pub fn replaceBuiltIns(self: *ToolEdit, allowed: *const ToolsField, loaded: *const ToolsField, selected: tool.Selection) !void {
        var retained = loaded.iterator();
        while (retained.next()) |name| if (!allowed.contains(name)) return error.LoadedToolsNotAllowed;
        self.* = .{};
        var names = allowed.iterator();
        while (names.next()) |name| {
            if (std.meta.stringToEnum(tool.BuiltInTool, name) == null) try self.allowed.insert(name);
        }
        var builtins = selected.iterator();
        while (builtins.next()) |builtin| try self.allowed.insert(@tagName(builtin));
        var initial = loaded.iterator();
        while (initial.next()) |name| {
            if (std.meta.stringToEnum(tool.BuiltInTool, name)) |builtin| {
                if (!selected.contains(builtin)) continue;
            }
            try self.loaded.append(name);
        }
    }
};

test "tool picker replacement preserves arbitrary allowed and loaded intent across the built-in domain" {
    const initial: tool.Selection = .full;
    var allowed: ToolsField = try .of(&.{ "lookup", "none" });
    var builtins = initial.iterator();
    while (builtins.next()) |builtin| try allowed.insert(@tagName(builtin));
    const loaded = allowed;
    for (0..(@as(usize, 1) << std.enums.values(tool.BuiltInTool).len)) |bits| {
        var selected: tool.Selection = .empty;
        for (std.enums.values(tool.BuiltInTool), 0..) |builtin, index| {
            if (bits & (@as(usize, 1) << @intCast(index)) != 0) selected.insert(builtin);
        }
        var edited: ToolEdit = .{};
        try edited.replaceBuiltIns(&allowed, &loaded, selected);
        try std.testing.expect(edited.allowed.contains("lookup") and edited.allowed.contains("none"));
        try std.testing.expect(edited.loaded.contains("lookup") and edited.loaded.contains("none"));
        for (std.enums.values(tool.BuiltInTool)) |builtin| {
            try std.testing.expectEqual(selected.contains(builtin), edited.allowed.contains(@tagName(builtin)));
            try std.testing.expectEqual(selected.contains(builtin), edited.loaded.contains(@tagName(builtin)));
        }
        try std.testing.expectEqualStrings(edited.allowed.names.slice(), edited.loaded.names.slice());
    }
}

test "tool picker replacement retains explicit empty singleton none and unreachable intent for admission" {
    const cases = [_]struct { allowed: []const []const u8, loaded: []const []const u8, selected: tool.Selection, want_allowed: []const u8, want_loaded: []const u8 }{
        .{ .allowed = &.{}, .loaded = &.{}, .selected = .empty, .want_allowed = "", .want_loaded = "" },
        .{ .allowed = &.{ "bash", "none" }, .loaded = &.{ "bash", "none" }, .selected = .empty, .want_allowed = "none", .want_loaded = "none" },
        .{ .allowed = &.{ "bash", "find_tools", "lookup" }, .loaded = &.{ "find_tools", "lookup" }, .selected = .initOne(.find_tools), .want_allowed = "find_tools lookup", .want_loaded = "find_tools lookup" },
        .{ .allowed = &.{ "find_tools", "lookup" }, .loaded = &.{"lookup"}, .selected = .empty, .want_allowed = "lookup", .want_loaded = "lookup" },
        .{ .allowed = &.{ "bash", "find_tools", "lookup" }, .loaded = &.{ "bash", "find_tools" }, .selected = .initOne(.bash), .want_allowed = "bash lookup", .want_loaded = "bash" },
        .{ .allowed = &.{"bash"}, .loaded = &.{"bash"}, .selected = .initMany(&.{ .bash, .message_agent }), .want_allowed = "bash message_agent", .want_loaded = "bash" },
        .{ .allowed = &.{"bash"}, .loaded = &.{}, .selected = .initOne(.bash), .want_allowed = "bash", .want_loaded = "" },
    };
    for (cases) |case| {
        const allowed = try ToolsField.of(case.allowed);
        const loaded = try ToolsField.of(case.loaded);
        var edited: ToolEdit = .{};
        try edited.replaceBuiltIns(&allowed, &loaded, case.selected);
        try std.testing.expectEqualStrings(case.want_allowed, edited.allowed.names.slice());
        try std.testing.expectEqualStrings(case.want_loaded, edited.loaded.names.slice());
    }
}

test "tool picker refuses invalid initial loaded membership before selection can repair it" {
    const allowed = try ToolsField.of(&.{"bash"});
    for ([_][]const u8{ "lookup", "web_search" }) |invalid| {
        var loaded = try ToolsField.of(&.{"bash"});
        try loaded.insert(invalid);
        for ([_]tool.Selection{ .empty, .initOne(.bash), .full }) |selected| {
            var edited: ToolEdit = .{};
            try std.testing.expectError(error.LoadedToolsNotAllowed, edited.replaceBuiltIns(&allowed, &loaded, selected));
            try std.testing.expectEqual(@as(u8, 0), edited.allowed.count);
            try std.testing.expectEqual(@as(u8, 0), edited.loaded.count);
        }
    }
}

test "tool picker refuses a full allowed set rather than truncating MCP names" {
    var allowed: ToolsField = .{ .state = .value };
    for (0..@import("tool_name.zig").max_tools) |index| {
        var buffer: [16]u8 = undefined;
        try allowed.append(try std.fmt.bufPrint(&buffer, "mcp{d:0>3}", .{index}));
    }
    const loaded = allowed;
    var edited: ToolEdit = .{};
    try std.testing.expectError(error.InvalidJsonShape, edited.replaceBuiltIns(&allowed, &loaded, .initOne(.bash)));
    try std.testing.expectEqual(@import("tool_name.zig").max_tools, allowed.count);
    try std.testing.expectEqualStrings(allowed.names.slice(), loaded.names.slice());
}

test "tool picker adds allowed builtins without widening loaded intent" {
    const cases = [_]struct {
        allowed: []const []const u8,
        loaded: []const []const u8,
        selected: tool.Selection,
        want_allowed: []const u8,
    }{
        .{ .allowed = &.{"bash"}, .loaded = &.{"bash"}, .selected = .initMany(&.{ .bash, .web_search }), .want_allowed = "bash web_search" },
        .{ .allowed = &.{ "find_tools", "lookup" }, .loaded = &.{"find_tools"}, .selected = .initMany(&.{ .find_tools, .web_search }), .want_allowed = "find_tools lookup web_search" },
        .{ .allowed = &.{}, .loaded = &.{}, .selected = .initOne(.bash), .want_allowed = "bash" },
    };
    for (cases) |case| {
        const allowed = try ToolsField.of(case.allowed);
        const loaded = try ToolsField.of(case.loaded);
        var edited: ToolEdit = .{};
        try edited.replaceBuiltIns(&allowed, &loaded, case.selected);
        try std.testing.expectEqualStrings(case.want_allowed, edited.allowed.names.slice());
        try std.testing.expect(edited.loaded.eql(&loaded));
    }
}

test "a configuration's token fields admit decimal counts within the Store's integer and refuse every other spelling" {
    const Tokens = command_input.OptionalBounded(20);
    const cases = [_]struct { state: command_input.FieldState, text: []const u8 = "", allow_zero: bool, want: TokenError!?u64 }{
        .{ .state = .omitted, .allow_zero = false, .want = 7 },
        .{ .state = .explicit_null, .allow_zero = false, .want = null },
        .{ .state = .value, .text = "12", .allow_zero = false, .want = 12 },
        .{ .state = .value, .text = "0", .allow_zero = true, .want = 0 },
        .{ .state = .value, .text = "0", .allow_zero = false, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "+5", .allow_zero = true, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "5x", .allow_zero = true, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "", .allow_zero = true, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "", .allow_zero = false, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "-1", .allow_zero = true, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "+1", .allow_zero = false, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "1.5", .allow_zero = true, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "1_000", .allow_zero = false, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "1_000", .allow_zero = true, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = " 1", .allow_zero = true, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "\u{0661}", .allow_zero = true, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "9223372036854775808", .allow_zero = false, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "9223372036854775807", .allow_zero = true, .want = 9223372036854775807 },
        .{ .state = .value, .text = "9223372036854775808", .allow_zero = true, .want = error.InvalidTokenHeuristic },
        .{ .state = .value, .text = "18446744073709551616", .allow_zero = true, .want = error.InvalidTokenHeuristic },
    };
    for (cases) |case| {
        var field: Tokens = .{ .state = case.state };
        try field.value.set(case.text);
        try std.testing.expectEqual(case.want, configurationTokens(&field, 7, case.allow_zero));
    }
}

test "a Session selects the creation codec across every ordered pair of formats and keeps an unchanged model pinned" {
    var served = provider_route.builtIns(.endpoint);
    for (connection.configurable_codecs, 0..) |codec, index| {
        var text: [16]u8 = undefined;
        const name = connection.Name.parse(try std.fmt.bufPrint(&text, "route{d}", .{index})).?;
        try served.put(.{ .name = name, .label = .{}, .route = .endpoint, .formats = .{ .fixed = .{ .codec = codec, .web_search = false } } });
    }
    const tokens: command_input.OptionalBounded(20) = .{};
    var provider: command_input.OptionalBounded(command_input.max_connection_bytes) = .{ .state = .value };
    var request: ProviderRequest = .{ .compaction_trigger = &tokens, .output_reservation = &tokens, .provider = &provider, .model = "model", .effort = null };
    for (served.items()) |from| for (served.items()) |to| {
        try provider.value.set(to.name.slice());
        const basis: Basis = .{ .saved = .{ .provider = from.name, .model = "model", .codec = from.formats.fixed.codec } };
        const result = chooseProvider(request, basis, &served).chosen;
        try std.testing.expectEqual(to.formats.fixed.codec, result.codec);
        try std.testing.expectEqual(!from.name.eql(to.name), result.change == .connection);
    };
    try provider.value.set("openai");
    const pin: Basis = .{ .saved = .{ .provider = provider_route.nameOf(.openai), .model = "model", .codec = .@"openai-responses/1" } };
    try std.testing.expectEqual(pin.saved.codec, chooseProvider(request, pin, &served).chosen.codec);
    request.model = "other";
    try std.testing.expectEqual(provider_name.Codec.@"openai-responses/2", chooseProvider(request, pin, &served).chosen.codec);
}

test "a new, changed or child Session chooses by model while a saved revision ignores assignment edits" {
    const name = connection.Name.parse("gateway").?;
    const responses: connection.Endpoint = .{ .family = .responses, .dialect = .@"openai-responses/3", .web_search = true };
    const chat: connection.Endpoint = .{ .family = .chat_completions, .dialect = .@"openai-chat-completions/1", .web_search = false };
    const alternate = @import("model_catalog.zig").persistent_reasoning_ids[0];
    const rule: connection.Assignment = .{ .models = &.{alternate}, .family = chat.family };
    var policy: connection.Connection = .{
        .name = name,
        .label = "Gateway",
        .base_url = "https://gateway.example/v1",
        .credential = .none,
        .headers = &.{},
        .refusals = &.{},
        .formats = &.{ responses, chat },
        .assign = &.{rule},
        .models = .{ .list = .catalog, .allow = null },
    };
    var served = provider_route.builtIns(.endpoint);
    try served.put(.{ .name = name, .label = .{}, .route = .key_file, .formats = .{ .policy = &policy } });
    const tokens: command_input.OptionalBounded(20) = .{};
    const omitted: command_input.OptionalBounded(command_input.max_connection_bytes) = .{};
    const explicit: @TypeOf(omitted) = .{ .state = .value, .value = try .from(name.slice()) };
    var request: ProviderRequest = .{ .compaction_trigger = &tokens, .output_reservation = &tokens, .provider = &omitted, .model = alternate, .effort = null };
    for ([_]bool{ false, true }) |child| {
        const basis = connectionBasis(.{ .saved = null, .provider = if (child) &omitted else &explicit, .model = true, .workspace = !child, .parent = if (child) name else null }, &served).basis;
        for ([_]struct { id: []const u8, format: connection.Endpoint, next: []const u8, changed: connection.Codec }{
            .{ .id = "other", .format = responses, .next = alternate, .changed = chat.dialect },
            .{ .id = alternate, .format = chat, .next = "other", .changed = responses.dialect },
        }) |case| {
            request.model = case.id;
            const created = chooseProvider(request, basis, &served).chosen;
            try std.testing.expectEqual(case.format.dialect, created.codec);
            try std.testing.expectEqual(case.format.web_search, created.runsTool("web_search"));
            const saved: Basis = .{ .saved = .{ .provider = name, .model = created.model, .codec = created.codec } };
            request.model = case.next;
            const changed = chooseProvider(request, saved, &served).chosen;
            try std.testing.expectEqual(case.changed, changed.codec);
        }
    }
    request.model = alternate;
    const first = chooseProvider(request, .{ .created = name }, &served).chosen;
    const pinned: Basis = .{ .saved = .{ .provider = first.provider, .model = first.model, .codec = first.codec } };
    policy.assign = &.{};
    const kept = chooseProvider(request, pinned, &served).chosen;
    try std.testing.expectEqual(chat.dialect, kept.codec);
    try std.testing.expect(!kept.runsTool("web_search"));
    request.effort = .persistent;
    const clock = chooseProvider(request, .{ .created = name }, &served).chosen.codec;
    try std.testing.expect(clock.clientClock());
    policy.assign = &.{rule};
    const persistent: SavedConnection = .{ .provider = name, .model = alternate, .codec = clock };
    try std.testing.expectEqual(clock, chooseProvider(request, .{ .saved = persistent }, &served).chosen.codec);
    try std.testing.expectEqual(chat.dialect, chooseProvider(request, .{ .created = name }, &served).chosen.codec);
    request.model = "other";
    policy.assign = &.{.{ .models = &.{"other"}, .family = chat.family }};
    try std.testing.expectEqual(Rejection.connection_wire_differs, chooseProvider(request, .{ .saved = persistent }, &served).rejected);
    try std.testing.expectEqual(Rejection.connection_wire_differs, chooseProvider(request, .{ .saved = persistent }, &.{}).rejected);
}

test "a persistent Session can move only to a connection serving its saved client clock" {
    const served = provider_route.builtIns(.key_file);
    const tokens: command_input.OptionalBounded(20) = .{};
    var provider: command_input.OptionalBounded(command_input.max_connection_bytes) = .{ .state = .value };
    const request: ProviderRequest = .{ .compaction_trigger = &tokens, .output_reservation = &tokens, .provider = &provider, .model = "gpt-6.3-astra", .effort = .persistent };
    for (served.items()) |from| for (served.items()) |to| {
        try provider.value.set(to.name.slice());
        const clock = served.protocols(from.name.slice()).creation(request.model, .persistent).?;
        const result = chooseProvider(request, .{ .saved = .{ .provider = from.name, .model = request.model, .codec = clock } }, &served);
        if (clock == served.protocols(to.name.slice()).creation(request.model, .persistent)) {
            try std.testing.expectEqual(clock, result.chosen.codec);
        } else {
            try std.testing.expectEqual(Rejection.connection_wire_differs, result.rejected);
        }
    };
}

test "a new Session takes its connection from the request, its parent or the one served connection, and a saved Session keeps its own" {
    const several = provider_route.builtIns(.endpoint);
    var one: provider_route.Served = .{};
    try one.put(provider_route.builtIn(.openai, .key_file));
    const none: provider_route.Served = .{};
    const codex: SavedConnection = .{ .provider = connection.Name.parse("codex").?, .model = "model", .codec = .@"openai-responses/2" };
    const Want = union(enum) { saved, created: []const u8, missing: u3, rejected: Rejection };
    const Row = struct {
        saved: ?SavedConnection = null,
        provider: ?[]const u8 = null,
        model: bool = true,
        workspace: bool = true,
        parent: ?[]const u8 = null,
        served: enum { several, one, none } = .several,
        want: Want,
    };
    const model_bit: u3 = 1 << @backingInt(required_settings.Setting.model);
    const workspace_bit: u3 = 1 << @backingInt(required_settings.Setting.workspace);
    const connection_bit: u3 = 1 << @backingInt(required_settings.Setting.connection);
    const rows = [_]Row{
        .{ .saved = codex, .want = .saved },
        .{ .saved = codex, .provider = "not a name", .model = false, .workspace = false, .want = .saved },
        .{ .provider = "not a name", .want = .{ .rejected = .unknown_connection } },
        .{ .provider = "not a name", .model = false, .want = .{ .rejected = .unknown_connection } },
        .{ .provider = "ghost", .want = .{ .rejected = .connection_unserved } },
        .{ .provider = "ghost", .model = false, .workspace = false, .want = .{ .rejected = .connection_unserved } },
        .{ .provider = "chatgpt", .want = .{ .created = "chatgpt" } },
        .{ .provider = "chatgpt", .parent = "openai", .want = .{ .created = "chatgpt" } },
        .{ .parent = "openai", .workspace = false, .want = .{ .created = "openai" } },
        .{ .parent = "chatgpt", .served = .one, .workspace = false, .want = .{ .created = "chatgpt" } },
        .{ .parent = "chatgpt", .model = false, .workspace = false, .want = .{ .missing = model_bit } },
        .{ .want = .{ .missing = connection_bit } },
        .{ .served = .one, .want = .{ .created = "openai" } },
        .{ .served = .none, .want = .{ .created = "codex" } },
        .{ .provider = "openai", .model = false, .want = .{ .missing = model_bit } },
        .{ .provider = "openai", .workspace = false, .want = .{ .missing = workspace_bit } },
        .{ .model = false, .workspace = false, .want = .{ .missing = model_bit | workspace_bit | connection_bit } },
    };
    for (rows) |row| {
        errdefer std.debug.print("connection basis: provider={?s} model={} workspace={}\n", .{ row.provider, row.model, row.workspace });
        var provider: command_input.OptionalBounded(command_input.max_connection_bytes) = .{};
        if (row.provider) |text| {
            provider.state = .value;
            try provider.value.set(text);
        }
        const parent: ?connection.Name = if (row.parent) |text| connection.Name.parse(text).? else null;
        const got = connectionBasis(.{ .saved = row.saved, .provider = &provider, .model = row.model, .workspace = row.workspace, .parent = parent }, switch (row.served) {
            .several => &several,
            .one => &one,
            .none => &none,
        });
        switch (row.want) {
            .saved => try std.testing.expect(got.basis.saved.provider.eql(codex.provider)),
            .created => |name| try std.testing.expectEqualStrings(name, got.basis.created.slice()),
            .missing => |bits| try std.testing.expectEqual(@as(u8, bits), got.missing.stored()),
            .rejected => |code| try std.testing.expectEqual(code, got.rejected),
        }
    }
}

test "a configuration chooses its connection after its token fields, and refuses a switch or a tool that connection cannot take" {
    var served = provider_route.builtIns(.endpoint);
    try served.put(.{ .name = connection.Name.parse("work").?, .label = .{}, .route = .key_file, .formats = .{ .fixed = .{ .codec = .@"openai-responses/3", .web_search = true } } });
    try served.put(.{ .name = connection.Name.parse("plain").?, .label = .{}, .route = .key_file, .formats = .{ .fixed = .{ .codec = .@"openai-responses/3", .web_search = false } } });
    const host = tool_record.built_in_tool_set;
    var servers = host;
    servers.configured_servers = &.{"docs"};
    const codex: SavedConnection = .{ .provider = connection.Name.parse("codex").?, .model = "model", .codec = .@"openai-responses/2" };
    const chatgpt: SavedConnection = .{ .provider = connection.Name.parse("chatgpt").?, .model = "model", .codec = .@"openai-responses/3" };
    const Want = union(enum) { rejected: Rejection, chosen: struct { []const u8, bool } };
    const Case = struct {
        trigger: ?[]const u8 = null,
        reservation: ?[]const u8 = null,
        provider: ?[]const u8 = null,
        saved: ?SavedConnection = null,
        creation: ?[]const u8 = null,
        tools: ?[]const []const u8 = null,
        lane: *const tool_record.HostToolSet = &host,
        want: Want,
    };
    const cases = [_]Case{
        .{ .creation = "codex", .want = .{ .chosen = .{ "codex", false } } },
        .{ .saved = codex, .want = .{ .chosen = .{ "codex", false } } },
        .{ .provider = "openai", .creation = "codex", .want = .{ .chosen = .{ "openai", false } } },
        .{ .provider = "openai", .saved = codex, .want = .{ .chosen = .{ "openai", true } } },
        .{ .provider = "codex", .saved = codex, .want = .{ .chosen = .{ "codex", false } } },
        .{ .provider = "work", .saved = .{ .provider = connection.Name.parse("retired").?, .model = "model", .codec = chatgpt.codec }, .want = .{ .chosen = .{ "work", true } } },
        .{ .provider = "work", .saved = chatgpt, .want = .{ .chosen = .{ "work", true } } },
        .{ .provider = "chatgpt", .saved = codex, .want = .{ .chosen = .{ "chatgpt", true } } },
        .{ .provider = "chatgpt", .saved = .{ .provider = codex.provider, .model = "model", .codec = .@"openai-client-clock/1" }, .want = .{ .rejected = .connection_wire_differs } },
        .{ .provider = "ghost", .saved = codex, .want = .{ .rejected = .connection_unserved } },
        .{ .provider = "ghost", .creation = "codex", .want = .{ .rejected = .connection_unserved } },
        .{ .provider = "not a name", .saved = codex, .want = .{ .rejected = .unknown_connection } },
        .{ .trigger = "1000", .reservation = "0", .saved = codex, .want = .{ .chosen = .{ "codex", false } } },
        .{ .trigger = "0", .provider = "not a name", .saved = codex, .want = .{ .rejected = .invalid_compaction_trigger } },
        .{ .trigger = "ten", .saved = codex, .want = .{ .rejected = .invalid_compaction_trigger } },
        .{ .trigger = "9223372036854775808", .saved = codex, .want = .{ .chosen = .{ "codex", false } } },
        .{ .reservation = "-1", .provider = "not a name", .saved = codex, .want = .{ .rejected = .invalid_output_reservation } },
        .{ .reservation = "9223372036854775808", .saved = codex, .want = .{ .rejected = .invalid_output_reservation } },
        .{ .trigger = "0", .reservation = "x", .saved = codex, .want = .{ .rejected = .invalid_compaction_trigger } },
        .{ .tools = &.{}, .saved = codex, .want = .{ .chosen = .{ "codex", false } } },
        .{ .tools = &.{ "bash", "web_search" }, .saved = codex, .want = .{ .chosen = .{ "codex", false } } },
        .{ .tools = &.{"web_search"}, .provider = "plain", .creation = "codex", .want = .{ .rejected = .provider_tool_missing } },
        .{ .tools = &.{"web_search"}, .provider = "work", .saved = chatgpt, .want = .{ .chosen = .{ "work", true } } },
        .{ .tools = &.{"lookup"}, .saved = codex, .want = .{ .rejected = .unknown_tool } },
        .{ .tools = &.{ "bash", "lookup" }, .saved = codex, .want = .{ .rejected = .unknown_tool } },
        .{ .tools = &.{ "bash", "lookup" }, .saved = codex, .lane = &servers, .want = .{ .rejected = .mcp_server_unavailable } },
        .{ .tools = &.{"lookup"}, .provider = "chatgpt", .saved = codex, .want = .{ .rejected = .unknown_tool } },
    };
    for (cases) |case| {
        var trigger: command_input.OptionalBounded(20) = .{};
        if (case.trigger) |text| {
            trigger.state = .value;
            try trigger.value.set(text);
        }
        var reservation: command_input.OptionalBounded(20) = .{};
        if (case.reservation) |text| {
            reservation.state = .value;
            try reservation.value.set(text);
        }
        var provider: command_input.OptionalBounded(command_input.max_connection_bytes) = .{};
        if (case.provider) |text| {
            provider.state = .value;
            try provider.value.set(text);
        }
        const tools: ToolsField = if (case.tools) |names| try .of(names) else .{};
        const basis: Basis = if (case.saved) |saved| .{ .saved = saved } else .{ .created = connection.Name.parse(case.creation.?).? };
        const got = chooseProvider(.{ .compaction_trigger = &trigger, .output_reservation = &reservation, .provider = &provider, .model = "model", .effort = null }, basis, &served);
        if (got == .chosen) if (got.chosen.toolsRejection(case.lane, &tools)) |code| {
            try std.testing.expectEqual(case.want.rejected, code);
            continue;
        };
        switch (case.want) {
            .rejected => |code| try std.testing.expectEqual(code, got.rejected),
            .chosen => |chosen| {
                try std.testing.expectEqualStrings(chosen[0], got.chosen.provider.slice());
                try std.testing.expectEqual(chosen[1], got.chosen.change == .connection);
            },
        }
    }
}

test "a child adopts its parent's Workspace, a saved Session compares a requested one, and a new Session adopts it" {
    for (std.enums.values(command_input.FieldState)) |requested| for ([_]bool{ false, true }) |saved| {
        try std.testing.expectEqual(WorkspaceCheck.adopt_inherited, workspaceCheck(true, true, requested, saved));
        if (requested == .value) continue;
        for ([_]bool{ false, true }) |inherits_parent| {
            try std.testing.expectEqual(WorkspaceCheck.keep, workspaceCheck(false, inherits_parent, requested, saved));
            try std.testing.expectEqual(WorkspaceCheck.keep, workspaceCheck(true, false, requested, saved));
        }
    };
    const rows = [_]struct { bool, bool, command_input.FieldState, bool, WorkspaceCheck }{
        .{ true, true, .value, false, .adopt_inherited },
        .{ true, true, .omitted, false, .adopt_inherited },
        .{ true, false, .value, false, .adopt_requested },
        .{ true, false, .omitted, false, .keep },
        .{ false, false, .value, true, .compare },
        .{ false, false, .explicit_null, true, .keep },
        .{ false, true, .value, true, .compare },
        .{ false, false, .omitted, true, .keep },
        .{ false, false, .value, false, .adopt_requested },
        .{ false, true, .value, false, .adopt_requested },
        .{ true, false, .value, true, .compare },
    };
    for (rows) |row| try std.testing.expectEqual(row[4], workspaceCheck(row[0], row[1], row[2], row[3]));
}
