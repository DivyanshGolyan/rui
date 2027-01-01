const std = @import("std");
const input = @import("command_input.zig");
const catalog = @import("model_catalog.zig");
const capability = @import("model_capability.zig");
const product = @import("product_defaults.zig");
const Provider = @import("provider_name.zig").Provider;

const Choice = input.OptionalBounded(16);
const Tokens = input.OptionalBounded(20);
pub const ToolCapabilities = struct {
    catalog_provider: ?[]const u8 = null,
    tool_result_images: bool,
    can_read_images: bool,
    web_search: bool,
};

const image_profile = profiles(product.creationTools(true, true));
const text_profile = profiles(product.creationTools(false, false));
pub const discovery_tool = "find_tools";
pub const unconditional_tools = &text_profile.without_search;
pub const all_default_tools = &image_profile.with_search;
const product_permission = choice(.value, product.permission_mode);

const Profiles = struct { with_search: input.ToolsField, without_search: input.ToolsField };

fn profiles(comptime text: []const u8) Profiles {
    @setEvalBranchQuota(10000);
    var out: input.ToolsField = .{ .state = .value };
    var local = out;
    var each = std.mem.tokenizeScalar(u8, text, ',');
    while (each.next()) |name| {
        out.insert(name) catch unreachable;
        if (!std.mem.eql(u8, name, "web_search")) local.insert(name) catch unreachable;
    }
    return .{ .with_search = out, .without_search = local };
}

fn creationProfile(model: []const u8, caps: ToolCapabilities) *const input.ToolsField {
    const offers_images = catalog.imageCapability(caps.catalog_provider, model) != .unsupported and caps.can_read_images and caps.tool_result_images;
    const profile = if (offers_images) &image_profile else &text_profile;
    return if (caps.web_search) &profile.with_search else &profile.without_search;
}

pub fn installedProfile(model: []const u8, caps: ToolCapabilities, host: *const @import("tool_record.zig").HostToolSet, out: *input.ToolsField) void {
    out.* = .{ .state = .value };
    var names = creationProfile(model, caps).iterator();
    while (names.next()) |name| {
        if (host.find(name) != null) out.append(name) catch unreachable;
    }
}

fn creationTools(requested: *const input.ToolsField, model: []const u8, caps: ToolCapabilities) *const input.ToolsField {
    return if (requested.state == .omitted) creationProfile(model, caps) else requested;
}

pub fn selectionToRead(creating: bool, requested: *const input.ToolsField, model: []const u8, caps: ToolCapabilities) ?*const input.ToolsField {
    if (creating) return creationTools(requested, model, caps);
    return if (requested.state == .value) requested else null;
}

fn creationPermission(requested: *const Choice) *const Choice {
    return if (requested.state == .omitted) &product_permission else requested;
}

fn planWindow(direct: ?Provider, model: []const u8) ?u64 {
    if (direct != .codex and direct != .chatgpt) return null;
    for (product.codex_plan_windows) |entry| {
        if (std.mem.eql(u8, entry.model, model)) return entry.tokens;
    }
    return null;
}

fn switchesCompactionDefault(request: Request) bool {
    if (request.switching) return true;
    const previous = request.previous_model orelse return false;
    if (std.mem.eql(u8, previous, request.model)) return false;
    return planWindow(request.direct_provider, previous) != null or planWindow(request.direct_provider, request.model) != null;
}

fn compactionTrigger(facts: []const catalog.Entry, direct: ?Provider, model: []const u8) u64 {
    const model_trigger = capability.limits(facts, model).context_window * product.compaction_trigger_percent / 100;
    const provider = direct orelse return model_trigger;
    if (planWindow(provider, model)) |window| return @min(model_trigger, window * product.compaction_trigger_percent / 100);
    const provider_trigger = for (product.provider_compaction_triggers) |entry| {
        if (std.mem.eql(u8, entry.provider, @tagName(provider))) break entry.tokens;
    } else model_trigger;
    const step_trigger = for (product.price_steps) |entry| {
        if (std.mem.eql(u8, entry.model, model)) break entry.tokens * product.compaction_trigger_percent / 100;
    } else model_trigger;
    return @min(provider_trigger, @min(model_trigger, step_trigger));
}

pub fn creationEffort(facts: []const catalog.Entry, codec: ?@import("provider_name.zig").Codec, saved: ?catalog.ReasoningEffort, model: []const u8) ?catalog.ReasoningEffort {
    return capability.startEffort(facts, codec, saved, model) orelse startEffort(facts, model);
}

pub fn startEffort(facts: []const catalog.Entry, model: []const u8) ?catalog.ReasoningEffort {
    const preferred = comptime std.meta.stringToEnum(catalog.ReasoningEffort, product.reasoning_effort).?;
    return capability.startEffort(facts, null, preferred, model) orelse blk: {
        const row = catalog.find(facts, model) orelse break :blk null;
        var efforts = row.efforts.iterator();
        break :blk efforts.next();
    };
}

pub const Request = struct {
    creating: bool,
    parent: ?Parent = null,
    direct_provider: ?Provider,
    codec: ?@import("provider_name.zig").Codec = null,
    model: []const u8,
    tool_capabilities: ToolCapabilities,
    tools: *const input.ToolsField,
    loaded_tools: *const input.ToolsField,
    permission_mode: *const Choice,
    reasoning_effort: *const Choice,
    compaction_trigger: *const Tokens,
    compaction_default_derived: ?bool = null,
    switching: bool = false,
    previous_model: ?[]const u8 = null,
    preferences: Preferences = .{},
};

pub const Preferences = struct {
    reasoning_effort: ?[]const u8 = null,
    permission_mode: ?[]const u8 = null,
};

pub const Resolved = struct {
    parent_refusal: ?ParentRefusal,
    tools: *const input.ToolsField,
    loaded_tools: *const input.ToolsField,
    permission_mode: Choice,
    reasoning_effort: Choice,
    compaction_trigger: Tokens,
    compaction_default_derived: ?bool,
};

pub fn requestedEffort(field: *const Choice, prefs: Preferences) ?catalog.ReasoningEffort {
    const text = switch (field.state) {
        .explicit_null => return null,
        .value => field.value.slice(),
        .omitted => prefs.reasoning_effort orelse return null,
    };
    return std.meta.stringToEnum(catalog.ReasoningEffort, text);
}

pub fn resolve(facts: []const catalog.Entry, request: Request) Resolved {
    var out: Resolved = .{
        .parent_refusal = null,
        .tools = request.tools,
        .loaded_tools = request.loaded_tools,
        .permission_mode = request.permission_mode.*,
        .reasoning_effort = request.reasoning_effort.*,
        .compaction_trigger = request.compaction_trigger.*,
        .compaction_default_derived = switch (request.compaction_trigger.state) {
            .value => false,
            .explicit_null => true,
            .omitted => if (request.creating) true else request.compaction_default_derived,
        },
    };
    if (request.creating) {
        out.tools = creationTools(request.tools, request.model, request.tool_capabilities);
        out.permission_mode = if (request.permission_mode.state == .omitted and request.parent != null)
            choice(.value, "ask")
        else
            creationPermission(request.permission_mode).*;
        if (request.permission_mode.state == .omitted) if (request.preferences.permission_mode) |saved| {
            if (std.meta.stringToEnum(@import("cli_value.zig").PermissionMode, saved)) |mode| {
                if (request.parent == null or request.parent.?.permission_mode != .ask or mode == .ask) {
                    out.permission_mode = choice(.value, saved);
                }
            }
        };
    }
    if (request.parent) |parent| out.parent_refusal = checkParent(parent, out.tools, &out.permission_mode);
    if (request.reasoning_effort.state == .explicit_null or (request.creating and request.reasoning_effort.state == .omitted)) {
        const saved_effort = requestedEffort(request.reasoning_effort, request.preferences);
        const effort_or_default = creationEffort(facts, request.codec, saved_effort, request.model);
        if (effort_or_default) |effort| {
            out.reasoning_effort.state = .value;
            out.reasoning_effort.value.set(@tagName(effort)) catch unreachable;
        } else {
            out.reasoning_effort.state = .explicit_null;
            out.reasoning_effort.value.len = 0;
        }
    }
    if (request.compaction_trigger.state == .explicit_null or
        (request.compaction_trigger.state == .omitted and (request.creating or (request.compaction_default_derived == true and switchesCompactionDefault(request)))))
    {
        out.compaction_trigger.state = .value;
        const text = std.fmt.bufPrint(&out.compaction_trigger.value.bytes, "{d}", .{compactionTrigger(facts, request.direct_provider, request.model)}) catch unreachable;
        out.compaction_trigger.value.len = text.len;
    }
    return out;
}

pub const Parent = struct {
    tools: []const u8,
    permission_mode: @import("cli_value.zig").PermissionMode,
};

pub const ParentRefusal = union(enum) {
    tools_not_in_parent: []const u8,
    permission_mode_wider_than_parent,
};

fn checkParent(parent: Parent, tools: *const input.ToolsField, permission: *const Choice) ?ParentRefusal {
    if (tools.state == .value) {
        var requested = tools.iterator();
        while (requested.next()) |name| {
            if (!listsName(parent.tools, name)) return .{ .tools_not_in_parent = name };
        }
    }
    if (parent.permission_mode == .ask and permission.state == .value and !permission.value.eql("ask")) return .permission_mode_wider_than_parent;
    return null;
}

pub fn listsName(list: []const u8, name: []const u8) bool {
    var members = std.mem.tokenizeAny(u8, list, ", ");
    while (members.next()) |member| if (std.mem.eql(u8, name, member)) return true;
    return false;
}

const text_capabilities: ToolCapabilities = .{ .catalog_provider = "openai", .tool_result_images = true, .can_read_images = false, .web_search = true };
const golden_tools = "bash configure_mcp_server find_tools list_mcp_servers list_models message_agent read_transcript search_sessions skill start_agent stop_action timer watch_github web_search";

fn choice(state: input.FieldState, text: []const u8) Choice {
    var value: Choice = .{ .state = state };
    value.value.set(text) catch unreachable;
    return value;
}

fn tokenField(state: input.FieldState, text: []const u8) Tokens {
    var value: Tokens = .{ .state = state };
    value.value.set(text) catch unreachable;
    return value;
}

test "CM-39 default compaction trigger" {
    const cases = [_]struct { provider: Provider, model: []const u8, tokens: u64 }{
        .{ .provider = .codex, .model = "gpt-6.1-sol", .tokens = 450000 },
        .{ .provider = .codex, .model = "gpt-6.1-terra", .tokens = 450000 },
        .{ .provider = .codex, .model = "gpt-6.2-sol", .tokens = 450000 },
        .{ .provider = .chatgpt, .model = "gpt-6.1-sol", .tokens = 450000 },
        .{ .provider = .codex, .model = "gpt-6.3-astra", .tokens = 244800 },
        .{ .provider = .codex, .model = "gpt-6-astra", .tokens = 244800 },
        .{ .provider = .codex, .model = "gpt-6.2-astra", .tokens = 244800 },
        .{ .provider = .codex, .model = "gpt-6-sol", .tokens = 244800 },
        .{ .provider = .codex, .model = "gpt-6.1-terra@eu", .tokens = 115200 },
        .{ .provider = .codex, .model = "openai/gpt-6.1-terra", .tokens = 115200 },
        .{ .provider = .codex, .model = "gpt-6.1-terra-extra", .tokens = 115200 },
        .{ .provider = .codex, .model = "gpt-5.3-codex-spark", .tokens = 115200 },
        .{ .provider = .codex, .model = "unlisted-model", .tokens = 115200 },
        .{ .provider = .chatgpt, .model = "gpt-6.1-terra", .tokens = 450000 },
        .{ .provider = .chatgpt, .model = "gpt-6.2-sol", .tokens = 450000 },
        .{ .provider = .chatgpt, .model = "gpt-5.3-codex-spark", .tokens = 115200 },
        .{ .provider = .chatgpt, .model = "unlisted-model", .tokens = 115200 },
        .{ .provider = .openai, .model = "gpt-6.1-terra", .tokens = 244800 },
        .{ .provider = .openai, .model = "gpt-6.2-sol", .tokens = 244800 },
        .{ .provider = .openai, .model = "gpt-5.3-codex-spark", .tokens = 115200 },
        .{ .provider = .openai, .model = "unlisted-model", .tokens = 115200 },
    };
    for (cases) |case| try std.testing.expectEqual(case.tokens, compactionTrigger(capability.default_facts, case.provider, case.model));
    try std.testing.expectEqual(@as(u64, 945000), compactionTrigger(capability.default_facts, null, "gpt-6.1-sol"));
    const narrow = [_]catalog.Entry{.{ .id = "gpt-6.1-sol", .context_window = 1000, .efforts = .empty, .provider = "openai" }};
    try std.testing.expectEqual(@as(u64, 900), compactionTrigger(&narrow, .codex, "gpt-6.1-sol"));
}

test "default compaction trigger is the provider trigger when the window and price step allow more" {
    const wide = [_]catalog.Entry{.{ .id = "unpriced-model", .context_window = 1000000, .efforts = .empty, .provider = "openai" }};
    try std.testing.expectEqual(@as(u64, 244800), compactionTrigger(&wide, .codex, "unpriced-model"));
}

fn creationFieldCases() !void {
    const models = [_]struct { id: []const u8, effort: ?[]const u8, compact: [3][]const u8 }{
        .{ .id = "gpt-6.1-sol", .effort = "low", .compact = .{ "450000", "450000", "244800" } },
        .{ .id = "gpt-4.1", .effort = null, .compact = .{ "244800", "244800", "942818" } },
        .{ .id = "unlisted-model", .effort = "low", .compact = .{ "115200", "115200", "115200" } },
    };
    const providers = [_]Provider{ .codex, .chatgpt, .openai };
    const states = [_]input.FieldState{ .omitted, .value, .explicit_null };
    var count: usize = 0;
    for (models) |model| for (providers, 0..) |provider, provider_index| for ([_]bool{ false, true }) |has_parent| {
        for (states) |tools_state| for (states) |loaded_state| for (states) |permission_state| for (states) |effort_state| for (states) |compact_state| {
            var tools = try input.ToolsField.of(&.{ "find_tools", "lookup", "read_transcript" });
            tools.state = tools_state;
            var loaded = try input.ToolsField.of(&.{ "find_tools", "read_transcript" });
            loaded.state = loaded_state;
            const permission = choice(permission_state, "ask");
            const effort = choice(effort_state, "high");
            const compact = tokenField(compact_state, "00042");
            const resolved = resolve(capability.default_facts, .{
                .creating = true,
                .parent = if (has_parent) .{ .tools = "bash,configure_mcp_server,find_tools,list_mcp_servers,list_models,lookup,message_agent,read_transcript,search_sessions,skill,start_agent,stop_action,timer,watch_github,web_search", .permission_mode = .ask } else null,
                .direct_provider = provider,
                .model = model.id,
                .tool_capabilities = text_capabilities,
                .tools = &tools,
                .loaded_tools = &loaded,
                .permission_mode = &permission,
                .reasoning_effort = &effort,
                .compaction_trigger = &compact,
            });
            if (tools_state == .omitted) {
                try std.testing.expectEqual(input.FieldState.value, resolved.tools.state);
                try std.testing.expectEqualStrings(golden_tools, resolved.tools.names.slice());
            } else try std.testing.expect(resolved.tools == &tools);
            try std.testing.expect(resolved.loaded_tools == &loaded);
            try std.testing.expectEqual(if (permission_state == .omitted) input.FieldState.value else permission_state, resolved.permission_mode.state);
            try std.testing.expectEqualStrings(if (permission_state == .omitted and !has_parent) "bypass" else "ask", resolved.permission_mode.value.slice());
            if (effort_state == .value) {
                try std.testing.expectEqual(input.FieldState.value, resolved.reasoning_effort.state);
                try std.testing.expectEqualStrings("high", resolved.reasoning_effort.value.slice());
            } else if (model.effort) |expected| {
                try std.testing.expectEqual(input.FieldState.value, resolved.reasoning_effort.state);
                try std.testing.expectEqualStrings(expected, resolved.reasoning_effort.value.slice());
            } else try std.testing.expectEqual(input.FieldState.explicit_null, resolved.reasoning_effort.state);
            try std.testing.expectEqual(input.FieldState.value, resolved.compaction_trigger.state);
            try std.testing.expectEqualStrings(if (compact_state == .value) "00042" else model.compact[provider_index], resolved.compaction_trigger.value.slice());
            if (has_parent) {
                const refusal = resolved.parent_refusal;
                try std.testing.expect(refusal == null);
            }
            try std.testing.expectEqual(tools_state, tools.state);
            try std.testing.expectEqual(loaded_state, loaded.state);
            try std.testing.expectEqual(effort_state, effort.state);
            try std.testing.expectEqual(compact_state, compact.state);
            count += 1;
        };
    };
    try std.testing.expectEqual(@as(usize, 4374), count);
}

const wide_model = [_]catalog.Entry{.{ .provider = "openai", .id = "wide", .context_window = 1000000, .efforts = .empty }};

test "compaction choice follows creation reset and real connection switches" {
    const tools = try input.ToolsField.of(&.{});
    const permission = choice(.omitted, "");
    const effort = choice(.omitted, "");
    for ([_]bool{ false, true }) |creating| for ([_]bool{ false, true }) |switching| {
        for ([_]?bool{ null, false, true }) |prior| for ([_]input.FieldState{ .omitted, .value, .explicit_null }) |state| {
            const compact = tokenField(state, "12345");
            const result = resolve(&wide_model, .{
                .creating = creating,
                .direct_provider = .openai,
                .model = "wide",
                .tool_capabilities = text_capabilities,
                .tools = &tools,
                .loaded_tools = &tools,
                .permission_mode = &permission,
                .reasoning_effort = &effort,
                .compaction_trigger = &compact,
                .compaction_default_derived = prior,
                .switching = switching,
            });
            const derived = state == .explicit_null or (state == .omitted and (creating or (switching and prior == true)));
            const expected_choice: ?bool = switch (state) {
                .value => false,
                .explicit_null => true,
                .omitted => if (creating) true else prior,
            };
            try std.testing.expectEqual(expected_choice, result.compaction_default_derived);
            try std.testing.expectEqual(if (derived) input.FieldState.value else state, result.compaction_trigger.state);
            try std.testing.expectEqualStrings(if (derived) "900000" else "12345", result.compaction_trigger.value.slice());
        };
    };
}

test "model-only compaction changes follow plan defaults and saved choice" {
    const models = [_]struct { id: []const u8, expanded: bool }{
        .{ .id = "gpt-6.1-sol", .expanded = true },
        .{ .id = "gpt-6.1-terra", .expanded = true },
        .{ .id = "gpt-6.2-sol", .expanded = true },
        .{ .id = "gpt-6-sol", .expanded = false },
        .{ .id = "gpt-6.3-astra", .expanded = false },
    };
    const tools = try input.ToolsField.of(&.{});
    const omitted = choice(.omitted, "");
    for ([_]Provider{ .codex, .chatgpt, .openai }) |provider| for (models, 0..) |before, i| for (models, 0..) |after, j| {
        const plan = provider != .openai;
        const changes = plan and i != j and (before.expanded or after.expanded);
        const previous: []const u8 = if (plan and before.expanded) "450000" else "244800";
        const selected: []const u8 = if (plan and after.expanded) "450000" else "244800";
        for ([_]?bool{ null, false, true }) |prior| for ([_]input.FieldState{ .omitted, .value, .explicit_null }) |state| {
            const compact = tokenField(state, previous);
            const result = resolve(capability.default_facts, .{
                .creating = false,
                .direct_provider = provider,
                .previous_model = before.id,
                .model = after.id,
                .tool_capabilities = text_capabilities,
                .tools = &tools,
                .loaded_tools = &tools,
                .permission_mode = &omitted,
                .reasoning_effort = &omitted,
                .compaction_trigger = &compact,
                .compaction_default_derived = prior,
            });
            const derived = state == .explicit_null or (state == .omitted and prior == true and changes);
            const provenance: ?bool = if (state == .omitted) prior else state == .explicit_null;
            try std.testing.expectEqual(provenance, result.compaction_default_derived);
            try std.testing.expectEqual(if (derived) input.FieldState.value else state, result.compaction_trigger.state);
            try std.testing.expectEqualStrings(if (derived) selected else previous, result.compaction_trigger.value.slice());
        };
    };
}

fn updateFieldCases() !void {
    const states = [_]input.FieldState{ .omitted, .value, .explicit_null };
    for (states) |tools_state| for (states) |loaded_state| for (states) |permission_state| for (states) |effort_state| for (states) |compact_state| {
        var tools = try input.ToolsField.of(&.{});
        tools.state = tools_state;
        var loaded = try input.ToolsField.of(&.{});
        loaded.state = loaded_state;
        const permission = choice(permission_state, "ask");
        const effort = choice(effort_state, "max");
        const compact = tokenField(compact_state, "00042");
        const resolved = resolve(capability.default_facts, .{
            .creating = false,
            .direct_provider = .codex,
            .model = "gpt-6.1-sol",
            .tool_capabilities = text_capabilities,
            .tools = &tools,
            .loaded_tools = &loaded,
            .permission_mode = &permission,
            .reasoning_effort = &effort,
            .compaction_trigger = &compact,
        });
        try std.testing.expect(resolved.tools == &tools and resolved.loaded_tools == &loaded);
        try std.testing.expectEqual(permission_state, resolved.permission_mode.state);
        try std.testing.expectEqualStrings("ask", resolved.permission_mode.value.slice());
        try std.testing.expectEqual(if (effort_state == .explicit_null) input.FieldState.value else effort_state, resolved.reasoning_effort.state);
        try std.testing.expectEqualStrings(if (effort_state == .explicit_null) "low" else "max", resolved.reasoning_effort.value.slice());
        try std.testing.expectEqual(if (compact_state == .explicit_null) input.FieldState.value else compact_state, resolved.compaction_trigger.state);
        try std.testing.expectEqualStrings(if (compact_state == .explicit_null) "450000" else "00042", resolved.compaction_trigger.value.slice());
    };
}

fn selectedModelCases() !void {
    const facts: []const catalog.Entry = &.{
        .{ .id = "gpt-6.1-sol", .context_window = 1000, .efforts = .init(.{ .high = true }), .provider = "openai" },
        .{ .id = "no-effort", .context_window = 2000, .efforts = .{}, .provider = "openai" },
        .{ .id = "no-window", .context_window = null, .efforts = .init(.{ .max = true }), .provider = "openai" },
    };
    try std.testing.expectEqual(catalog.ReasoningEffort.high, startEffort(facts, "gpt-6.1-sol").?);
    try std.testing.expect(startEffort(facts, "no-effort") == null);
    try std.testing.expectEqual(catalog.ReasoningEffort.max, startEffort(facts, "no-window").?);
    try std.testing.expectEqual(catalog.ReasoningEffort.low, startEffort(facts, "gpt-6-luna").?);
    const tools = try input.ToolsField.of(&.{});
    const permission = choice(.omitted, "");
    const compact = tokenField(.omitted, "");
    for (catalog.shipped) |row| {
        const scoped = catalog.forProvider(catalog.shipped, row.provider);
        const selected = startEffort(scoped, row.id);
        if (selected) |effort| {
            try std.testing.expect(row.efforts.contains(effort));
            if (row.efforts.contains(.low)) try std.testing.expectEqual(catalog.ReasoningEffort.low, effort) else {
                var efforts = row.efforts.iterator();
                try std.testing.expectEqual(efforts.next().?, effort);
            }
        } else try std.testing.expectEqual(@as(usize, 0), row.efforts.count());
        for (std.enums.values(catalog.ReasoningEffort)) |effort| {
            const explicit = choice(.value, @tagName(effort));
            const resolved = resolve(scoped, .{
                .creating = true,
                .direct_provider = .openai,
                .model = row.id,
                .tool_capabilities = text_capabilities,
                .tools = &tools,
                .loaded_tools = &tools,
                .permission_mode = &permission,
                .reasoning_effort = &explicit,
                .compaction_trigger = &compact,
            });
            try std.testing.expectEqualStrings(@tagName(effort), resolved.reasoning_effort.value.slice());
        }
    }
}

test "ADM-29 configuration field wire grammar" {
    const protocol = @import("protocol.zig");
    const Custody = struct {
        pub const File = struct {};
        pub const Budget = struct {};
        pub const Io = void;
        pub fn release(_: ?File, _: ?Budget, _: u64, _: Io) void {}
    };
    const fields = [_][]const u8{ "tools", "loadedTools", "permissionMode", "effort", "compactAt" };
    const values = [_][]const u8{ "[\"find_tools\",\"read_transcript\"]", "[\"read_transcript\"]", "\"ask\"", "\"high\"", "42" };
    const states = [_]input.FieldState{ .omitted, .value, .explicit_null };
    var total: usize = 0;
    var invalid: usize = 0;
    for ([_][]const u8{ "gpt-6.1-sol", "kimi-k2.6", "unlisted-model" }) |model| for ([_]bool{ false, true }) |has_parent| {
        for (states) |tools| for (states) |loaded| for (states) |mode| for (states) |effort| for (states) |compact| {
            const combination = [_]input.FieldState{ tools, loaded, mode, effort, compact };
            var bytes: [512]u8 = undefined;
            var json = std.Io.Writer.fixed(&bytes);
            try json.print("{{\"model\":\"{s}\"", .{model});
            if (has_parent) try json.writeAll(",\"parent\":\"k7m2qx\"");
            for (combination, fields, values) |state, field, value| {
                if (state != .omitted) try json.print(",\"{s}\":{s}", .{ field, if (state == .explicit_null) "null" else value });
            }
            try json.writeAll("}");
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json.buffered(), .{});
            var configuration: protocol.Requests(Custody).Configuration = .{ .workspace = .{ .value = .{ .len = 0 } } };
            const refusal = try protocol.parseAgentSpec(Custody, arena.allocator(), parsed.object, &configuration);
            const expected_field: ?[]const u8 = if (tools == .explicit_null) "spec.tools" else if (loaded == .explicit_null) "spec.loadedTools" else if (mode == .explicit_null) "spec.permissionMode" else null;
            if (expected_field) |field| {
                try std.testing.expect(refusal != null);
                try std.testing.expect(std.mem.startsWith(u8, refusal.?, field));
                invalid += 1;
            } else {
                try std.testing.expect(refusal == null);
                try std.testing.expectEqual(tools, configuration.tools.state);
                try std.testing.expectEqual(loaded, configuration.loaded_tools.state);
                try std.testing.expectEqual(mode, configuration.permission_mode.state);
                try std.testing.expectEqual(effort, configuration.reasoning_effort.state);
                try std.testing.expectEqual(compact, configuration.compaction_trigger.state);
            }
            total += 1;
        };
    };
    try std.testing.expectEqual(@as(usize, 1458), total);
    try std.testing.expectEqual(@as(usize, 1026), invalid);
}

test "child creation and later edits both enforce the supplied tool and permission grant" {
    const empty = try input.ToolsField.of(&.{});
    const read = try input.ToolsField.of(&.{"read_transcript"});
    const omitted = choice(.omitted, "");
    const bypass = choice(.value, "bypass");
    const compact = tokenField(.omitted, "");
    for ([_]bool{ true, false }) |creating| {
        var request: Request = .{
            .creating = creating,
            .parent = .{ .tools = "", .permission_mode = .ask },
            .direct_provider = .openai,
            .model = "wide",
            .tool_capabilities = text_capabilities,
            .tools = &empty,
            .loaded_tools = &.{},
            .permission_mode = &omitted,
            .reasoning_effort = &omitted,
            .compaction_trigger = &compact,
        };
        const limited = resolve(&wide_model, request);
        try std.testing.expect(limited.parent_refusal == null);
        try std.testing.expectEqual(0, limited.tools.count);
        if (creating) try std.testing.expectEqualStrings("ask", limited.permission_mode.value.slice());
        request.tools = &read;
        const denied = resolve(&wide_model, request).parent_refusal orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("read_transcript", denied.tools_not_in_parent);
        request.parent.?.tools = "read_transcript";
        try std.testing.expect(resolve(&wide_model, request).parent_refusal == null);
        request.permission_mode = &bypass;
        try std.testing.expect(resolve(&wide_model, request).parent_refusal.? == .permission_mode_wider_than_parent);
        request.parent.?.permission_mode = .bypass;
        try std.testing.expect(resolve(&wide_model, request).parent_refusal == null);
        request.permission_mode = &omitted;
        if (creating) try std.testing.expectEqualStrings("ask", resolve(&wide_model, request).permission_mode.value.slice());
    }
}

test "child compaction uses the selected connection" {
    const bindings = [_]struct { saved_provider: Provider, saved_compact_at: u64 }{
        .{ .saved_provider = .openai, .saved_compact_at = 900000 },
        .{ .saved_provider = .codex, .saved_compact_at = 244800 },
    };
    const omitted_tools: input.ToolsField = .{};
    const omitted_choice = choice(.omitted, "");
    const omitted_tokens = tokenField(.omitted, "");
    for (bindings) |binding| {
        try std.testing.expectEqual(binding.saved_compact_at, compactionTrigger(&wide_model, binding.saved_provider, "wide"));
        const resolved = resolve(&wide_model, .{
            .creating = true,
            .parent = .{ .tools = "bash,configure_mcp_server,find_tools,list_mcp_servers,list_models,message_agent,read_transcript,search_sessions,skill,start_agent,stop_action,timer,watch_github,web_search", .permission_mode = .bypass },
            .direct_provider = .codex,
            .model = "wide",
            .tool_capabilities = text_capabilities,
            .tools = &omitted_tools,
            .loaded_tools = &omitted_tools,
            .permission_mode = &omitted_choice,
            .reasoning_effort = &omitted_choice,
            .compaction_trigger = &omitted_tokens,
        });
        try std.testing.expect(resolved.parent_refusal == null);
        try std.testing.expectEqualStrings("244800", resolved.compaction_trigger.value.slice());
    }
}

fn preferenceCases() !void {
    const tools = try input.ToolsField.of(&.{});
    const compact = tokenField(.omitted, "");
    const states = [_]input.FieldState{ .omitted, .value, .explicit_null };
    const saved_modes = [_]?[]const u8{ null, "ask", "bypass", "invalid", "" };
    const saved_efforts = [_]?[]const u8{ null, "none", "low", "medium", "high", "xhigh", "max", "persistent", "invalid", "" };
    const parents = [_]?Parent{ null, .{ .tools = "", .permission_mode = .ask }, .{ .tools = "", .permission_mode = .bypass } };
    try std.testing.expectEqual(std.enums.values(catalog.ReasoningEffort).len + 3, saved_efforts.len);
    try std.testing.expectEqual(std.enums.values(@import("cli_value.zig").PermissionMode).len + 3, saved_modes.len);
    for (0..catalog.shipped.len + 1) |index| {
        const row = if (index < catalog.shipped.len) &catalog.shipped[index] else null;
        const model = if (row) |r| r.id else "unlisted-model";
        const facts: []const catalog.Entry = if (row != null) catalog.shipped[index..][0..1] else &.{};
        try std.testing.expectEqual(row, catalog.find(facts, model));
        for ([_]Provider{ .codex, .chatgpt, .openai }) |provider| for (parents) |parent| for (states) |mode_state| for (states) |effort_state| {
            const mode = choice(mode_state, "ask");
            const effort = choice(effort_state, "high");
            const base: Request = .{ .creating = true, .parent = parent, .direct_provider = provider, .model = model, .tool_capabilities = text_capabilities, .tools = &tools, .loaded_tools = &tools, .permission_mode = &mode, .reasoning_effort = &effort, .compaction_trigger = &compact };
            const fallback = resolve(facts, base);
            var update_base = base;
            update_base.creating = false;
            const update_without = resolve(facts, update_base);
            for (saved_modes) |saved_mode| for (saved_efforts) |saved_effort| {
                var request = base;
                request.preferences = .{ .permission_mode = saved_mode, .reasoning_effort = saved_effort };
                const actual = resolve(facts, request);
                var expected_mode = fallback.permission_mode;
                if (mode_state == .omitted) if (saved_mode) |saved| {
                    if (std.mem.eql(u8, saved, "ask") or (std.mem.eql(u8, saved, "bypass") and (parent == null or parent.?.permission_mode == .bypass))) expected_mode = choice(.value, saved);
                };
                try std.testing.expectEqual(expected_mode.state, actual.permission_mode.state);
                try std.testing.expectEqualStrings(expected_mode.value.slice(), actual.permission_mode.value.slice());
                const refused = parent != null and parent.?.permission_mode == .ask and expected_mode.state == .value and !expected_mode.value.eql("ask");
                try std.testing.expectEqual(refused, actual.parent_refusal != null);
                var expected_effort = fallback.reasoning_effort;
                if (effort_state == .omitted) if (saved_effort) |saved| {
                    if (std.meta.stringToEnum(catalog.ReasoningEffort, saved)) |parsed| {
                        const kept = if (parsed == .persistent) catalog.offersPersistentReasoning(model) else row == null or row.?.efforts.contains(parsed);
                        if (kept) expected_effort = choice(.value, saved);
                    }
                };
                try std.testing.expectEqual(expected_effort.state, actual.reasoning_effort.state);
                try std.testing.expectEqualStrings(expected_effort.value.slice(), actual.reasoning_effort.value.slice());
                request.creating = false;
                const update = resolve(facts, request);
                try std.testing.expectEqual(update_without.permission_mode.state, update.permission_mode.state);
                try std.testing.expectEqualStrings(update_without.permission_mode.value.slice(), update.permission_mode.value.slice());
                try std.testing.expectEqual(update_without.reasoning_effort.state, update.reasoning_effort.state);
                try std.testing.expectEqualStrings(update_without.reasoning_effort.value.slice(), update.reasoning_effort.value.slice());
            };
        };
    }
}

fn selectedPreferenceCases() !void {
    const tools = try input.ToolsField.of(&.{});
    const omitted = choice(.omitted, "");
    const compact = tokenField(.omitted, "");
    var selected = catalog.shipped[0];
    selected.id = "custom-model";
    const request: Request = .{ .creating = true, .direct_provider = .openai, .model = "custom-model", .tool_capabilities = text_capabilities, .tools = &tools, .loaded_tools = &tools, .permission_mode = &omitted, .reasoning_effort = &omitted, .compaction_trigger = &compact, .preferences = .{ .reasoning_effort = "max" } };
    selected.efforts = .initMany(&.{ .low, .max });
    const accepted = resolve(&.{selected}, request);
    try std.testing.expectEqualStrings("max", accepted.reasoning_effort.value.slice());
    selected.efforts = .initOne(.low);
    const ignored = resolve(&.{selected}, request);
    try std.testing.expectEqualStrings("low", ignored.reasoning_effort.value.slice());
    selected.efforts = .empty;
    const no_effort = resolve(&.{selected}, request);
    try std.testing.expectEqual(input.FieldState.explicit_null, no_effort.reasoning_effort.state);
}

fn toolProfileCases() !void {
    const cases = [_]struct { owner: []const u8 = "openai", model: []const u8, accepts_images: bool }{
        .{ .owner = "edenai", .model = "gpt-3.5-turbo", .accepts_images = false },
        .{ .model = "gpt-3.5-turbo", .accepts_images = true },
        .{ .owner = "azure", .model = "gpt-3.5-turbo-0125", .accepts_images = false },
        .{ .owner = "azure", .model = "gpt-3.5-turbo-1106", .accepts_images = false },
        .{ .owner = "azure", .model = "gpt-3.5-turbo-instruct", .accepts_images = false },
        .{ .model = "gpt-6.1-sol", .accepts_images = true },
        .{ .model = "gpt-4.1", .accepts_images = true },
        .{ .model = "unlisted-model", .accepts_images = true },
        .{ .model = "gpt-3.5-turbo-next", .accepts_images = true },
    };
    const text_allowed = golden_tools;
    const image_allowed = "bash configure_mcp_server find_tools list_mcp_servers list_models message_agent read_image read_transcript search_sessions skill start_agent stop_action timer watch_github web_search";
    const parent_text = "bash,configure_mcp_server,find_tools,list_mcp_servers,list_models,message_agent,read_transcript,search_sessions,skill,start_agent,stop_action,timer,watch_github,web_search";
    const parent_image = "bash,configure_mcp_server,find_tools,list_mcp_servers,list_models,message_agent,read_image,read_transcript,search_sessions,skill,start_agent,stop_action,timer,watch_github,web_search";
    const mode = choice(.value, "ask");
    const effort = choice(.omitted, "");
    const compact = tokenField(.omitted, "");
    for (cases) |case| for ([_]bool{ false, true }) |tool_result_images| for ([_]bool{ false, true }) |can_read| for ([_]bool{ false, true }) |parent_has_image| for ([_]bool{ false, true }) |web_search| {
        for ([_]input.FieldState{ .omitted, .value, .explicit_null }) |tools_state| for ([_]input.FieldState{ .omitted, .value, .explicit_null }) |loaded_state| {
            var tools = try input.ToolsField.of(&.{"read_transcript"});
            var loaded = try input.ToolsField.of(&.{"read_transcript"});
            tools.state = tools_state;
            loaded.state = loaded_state;
            const image = case.accepts_images and can_read and tool_result_images;
            var request: Request = .{
                .creating = true,
                .parent = .{ .tools = if (parent_has_image) parent_image else parent_text, .permission_mode = .ask },
                .direct_provider = .codex,
                .model = case.model,
                .tool_capabilities = .{ .catalog_provider = case.owner, .tool_result_images = tool_result_images, .can_read_images = can_read, .web_search = web_search },
                .tools = &tools,
                .loaded_tools = &loaded,
                .permission_mode = &mode,
                .reasoning_effort = &effort,
                .compaction_trigger = &compact,
            };
            const selected = selectionToRead(true, &tools, case.model, request.tool_capabilities);
            const result = resolve(catalog.forProvider(catalog.shipped, case.owner), request);
            try std.testing.expect(selected == result.tools);
            try std.testing.expect(selectionToRead(false, &tools, case.model, request.tool_capabilities) == if (tools_state == .value) &tools else null);
            if (tools_state == .omitted) {
                const allowed: []const u8 = if (image) image_allowed else text_allowed;
                try std.testing.expectEqualStrings(if (web_search) allowed else allowed[0 .. allowed.len - " web_search".len], result.tools.names.slice());
            } else try std.testing.expect(result.tools == &tools);
            try std.testing.expect(result.loaded_tools == &loaded);
            if (tools_state == .omitted and image and !parent_has_image) {
                try std.testing.expectEqualStrings("read_image", result.parent_refusal.?.tools_not_in_parent);
            } else try std.testing.expect(result.parent_refusal == null);
            request.creating = false;
            const update = resolve(catalog.forProvider(catalog.shipped, case.owner), request);
            try std.testing.expect(update.tools == &tools and update.loaded_tools == &loaded);
            try std.testing.expect(update.parent_refusal == null);
        };
    };
}

test "a saved persistent effort starts a new Session only on a reviewed model over a codec that carries it" {
    const tools = try input.ToolsField.of(&.{});
    const omitted = choice(.omitted, "");
    const compact = tokenField(.omitted, "");
    const Case = struct { model: []const u8, codec: ?@import("provider_name.zig").Codec, kept: bool };
    for ([_]Case{
        .{ .model = "gpt-6.3-astra", .codec = .@"openai-responses/2", .kept = true },
        .{ .model = "gpt-6.3-astra", .codec = .@"openai-responses/3", .kept = false },
        .{ .model = "gpt-6.3-astra", .codec = null, .kept = true },
        .{ .model = "gpt-6.3-astra", .codec = .@"openai-chat-completions/1", .kept = false },
        .{ .model = "unlisted-model", .codec = .@"openai-responses/2", .kept = false },
    }) |case| {
        const request: Request = .{ .creating = true, .direct_provider = .openai, .model = case.model, .codec = case.codec, .tool_capabilities = text_capabilities, .tools = &tools, .loaded_tools = &tools, .permission_mode = &omitted, .reasoning_effort = &omitted, .compaction_trigger = &compact, .preferences = .{ .reasoning_effort = "persistent" } };
        const resolved = resolve(&.{}, request);
        try std.testing.expectEqual(case.kept, resolved.reasoning_effort.state == .value and resolved.reasoning_effort.value.eql("persistent"));
    }
}

test "ADM-28 configuration default resolution" {
    try creationFieldCases();
    try updateFieldCases();
    try selectedModelCases();
    try preferenceCases();
    try selectedPreferenceCases();
    try toolProfileCases();
}
