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

pub const SavedConnection = struct { provider: connection.Name, codec: provider_name.Codec };

fn switchRejection(saved: SavedConnection, requested: connection.Name, served: *const provider_route.Served) ?Rejection {
    if (requested.eql(saved.provider)) return null;
    const protocols = served.protocols(requested.slice());
    const codec = protocols.configured orelse return .connection_unserved;
    if (saved.codec.clientClock()) return if (protocols.servesSaved(saved.codec)) null else .connection_wire_differs;
    return if (codec == saved.codec) null else .connection_wire_differs;
}

pub fn toolsRejection(host_tool_set: *const tool_record.HostToolSet, served: *const provider_route.Served, provider: connection.Name, tools: *const ToolsField) ?Rejection {
    const binding = served.binding(provider.slice());
    var names = tools.iterator();
    while (names.next()) |name| {
        const owner = switch (host_tool_set.resolve(name)) {
            .found => |index| host_tool_set.records[index].owner,
            .matched => |hit| hit.owner,
            .app => continue,
            .unknown_tool => return .unknown_tool,
            .mcp_server_unavailable => return .mcp_server_unavailable,
        };
        if (owner == .provider and !binding.runsTool(name)) return .provider_tool_missing;
    }
    return null;
}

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
    if (explicit) |name| if (served.protocols(name.slice()).configured == null) return .{ .rejected = .connection_unserved };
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
    tools: *const ToolsField,
};

pub const ProviderChoice = union(enum) {
    rejected: Rejection,
    chosen: struct { provider: connection.Name, switching: bool },
};

pub fn chooseProvider(
    requested: ProviderRequest,
    basis: Basis,
    served: *const provider_route.Served,
    lane_tools: *const tool_record.HostToolSet,
) ProviderChoice {
    if (requested.compaction_trigger.state == .value) _ = tokenCount(requested.compaction_trigger.value.slice(), false) catch return .{ .rejected = .invalid_compaction_trigger };
    _ = configurationTokens(requested.output_reservation, null, true) catch return .{ .rejected = .invalid_output_reservation };
    const provider = if (requested.provider.state == .value)
        connection.Name.parse(requested.provider.value.slice()) orelse return .{ .rejected = .unknown_connection }
    else switch (basis) {
        .saved => |saved| saved.provider,
        .created => |created| created,
    };
    var switching = false;
    switch (basis) {
        .saved => |existing| {
            if (switchRejection(existing, provider, served)) |rejection| return .{ .rejected = rejection };
            switching = !provider.eql(existing.provider);
        },
        .created => {},
    }
    if (requested.tools.state == .value) if (toolsRejection(lane_tools, served, provider, requested.tools)) |rejection| return .{ .rejected = rejection };
    return .{ .chosen = .{ .provider = provider, .switching = switching } };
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

test "a Session switches only to a served connection of its own wire format, over every pair of built-in names" {
    var served = provider_route.builtIns(.endpoint);
    try served.put(.{ .name = connection.Name.parse("work").?, .label = .{}, .route = .key_file, .codec = .@"openai-responses/3", .web_search = true });
    const names = [_][]const u8{ "codex", "chatgpt", "openai", "work", "ghost" };
    for (names) |from| for (names) |to| {
        const from_codec = served.protocols(from).configured orelse continue;
        const saved: SavedConnection = .{ .provider = connection.Name.parse(from).?, .codec = from_codec };
        const expected: ?Rejection = if (std.mem.eql(u8, from, to)) null else if (served.protocols(to).configured) |codec|
            (if (codec == from_codec) null else .connection_wire_differs)
        else
            .connection_unserved;
        try std.testing.expectEqual(expected, switchRejection(saved, connection.Name.parse(to).?, &served));
    };
    const gone: SavedConnection = .{ .provider = connection.Name.parse("retired").?, .codec = .@"openai-responses/3" };
    try std.testing.expectEqual(@as(?Rejection, null), switchRejection(gone, connection.Name.parse("work").?, &served));
    const chat: SavedConnection = .{ .provider = connection.Name.parse("chatgpt").?, .codec = .@"openai-responses/3" };
    try std.testing.expectEqual(@as(?Rejection, null), switchRejection(chat, connection.Name.parse("work").?, &served));
}

test "a new Session takes its connection from the request, its parent or the one served connection, and a saved Session keeps its own" {
    const several = provider_route.builtIns(.endpoint);
    var one: provider_route.Served = .{};
    try one.put(provider_route.builtIn(.openai, .key_file));
    const none: provider_route.Served = .{};
    const codex: SavedConnection = .{ .provider = connection.Name.parse("codex").?, .codec = .@"openai-responses/2" };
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
    try served.put(.{ .name = connection.Name.parse("work").?, .label = .{}, .route = .key_file, .codec = .@"openai-responses/3", .web_search = true });
    try served.put(.{ .name = connection.Name.parse("plain").?, .label = .{}, .route = .key_file, .codec = .@"openai-responses/3", .web_search = false });
    const host = tool_record.built_in_tool_set;
    var servers = host;
    servers.configured_servers = &.{"docs"};
    const codex: SavedConnection = .{ .provider = connection.Name.parse("codex").?, .codec = .@"openai-responses/2" };
    const chatgpt: SavedConnection = .{ .provider = connection.Name.parse("chatgpt").?, .codec = .@"openai-responses/3" };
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
        .{ .provider = "work", .saved = chatgpt, .want = .{ .chosen = .{ "work", true } } },
        .{ .provider = "chatgpt", .saved = codex, .want = .{ .rejected = .connection_wire_differs } },
        .{ .provider = "ghost", .saved = codex, .want = .{ .rejected = .connection_unserved } },
        .{ .provider = "ghost", .creation = "codex", .want = .{ .chosen = .{ "ghost", false } } },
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
        .{ .tools = &.{"lookup"}, .provider = "chatgpt", .saved = codex, .want = .{ .rejected = .connection_wire_differs } },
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
        const got = chooseProvider(.{ .compaction_trigger = &trigger, .output_reservation = &reservation, .provider = &provider, .tools = &tools }, basis, &served, case.lane);
        switch (case.want) {
            .rejected => |code| try std.testing.expectEqual(code, got.rejected),
            .chosen => |chosen| {
                try std.testing.expectEqualStrings(chosen[0], got.chosen.provider.slice());
                try std.testing.expectEqual(chosen[1], got.chosen.switching);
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
