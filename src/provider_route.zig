const std = @import("std");
const connection = @import("connection.zig");
const provider_name = @import("provider_name.zig");
const Provider = provider_name.Provider;

pub const Route = enum { unserved, endpoint, chatgpt_device, key_file, chatgpt_plan };

pub const max_served = connection.max_served;
comptime {
    if (built_in_names.len > connection.max_built_in) @compileError("connection.max_built_in is below the built-in provider count");
}

pub const Label = struct {
    bytes: [connection.max_label_bytes]u8 = @splat(0),
    len: u8 = 0,

    pub fn parse(text: []const u8) ?Label {
        if (text.len > connection.max_label_bytes) return null;
        var label: Label = .{ .len = @intCast(text.len) };
        @memcpy(label.bytes[0..text.len], text);
        return label;
    }

    pub fn slice(self: *const Label) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Entry = struct {
    name: connection.Name,
    label: Label,
    route: Route,
    codec: provider_name.Codec,
    web_search: bool,
    policy: ?*const connection.Connection = null,
    legacy_gateway: bool = false,
};

const catalog = @import("model_catalog.zig");
const Codec = provider_name.Codec;

pub const Protocols = struct {
    configured: ?Codec = null,
    persistent: ?Codec = null,

    fn authenticated(codec: Codec) Protocols {
        return .{ .configured = codec, .persistent = switch (codec) {
            .@"openai-responses/1", .@"openai-responses/2" => .@"openai-client-clock/1",
            .@"openai-responses/3" => .@"openai-plan-clock/1",
            else => null,
        } };
    }

    pub fn ofProvider(provider: Provider) Protocols {
        return .authenticated(provider.facts().codec);
    }

    pub fn servesSaved(self: Protocols, codec: Codec) bool {
        return !codec.clientClock() or self.persistent == codec;
    }

    pub fn creation(self: Protocols, model: []const u8, effort: ?catalog.ReasoningEffort) ?Codec {
        if (effort == .persistent and catalog.offersPersistentReasoning(model)) return self.persistent orelse self.configured;
        return self.configured;
    }
};

pub const Served = struct {
    configured: []const connection.Connections.Entry = &.{},
    entries: [max_served]Entry = undefined,
    len: usize = 0,

    pub fn put(self: *Served, entry: Entry) error{ServedFull}!void {
        if (self.len == max_served) return error.ServedFull;
        self.entries[self.len] = entry;
        self.len += 1;
    }

    pub fn items(self: *const Served) []const Entry {
        return self.entries[0..self.len];
    }

    pub fn of(self: *const Served, name: []const u8) ?*const Entry {
        for (self.items()) |*entry| if (std.mem.eql(u8, entry.name.slice(), name)) return entry;
        return null;
    }

    pub fn binding(self: *const Served, name: []const u8) Binding {
        const parsed = connection.Name.parse(name) orelse return .{};
        for (self.configured) |*configured| {
            if (configured.value.name.eql(parsed)) return Binding.configured(&configured.value);
        }
        if (self.of(name)) |entry| {
            if (entry.policy) |policy| return Binding.configured(policy);
            if (entry.legacy_gateway) return .{};
        }
        return Binding.builtIn(parsed);
    }

    pub fn catalogProvider(self: *const Served, name: []const u8) ?[]const u8 {
        return self.binding(name).provider;
    }

    pub fn imageCostRule(self: *const Served, name: []const u8, model: []const u8) ?catalog.ImageCostRule {
        const provider = self.binding(name).direct orelse return null;
        return catalog.imageCostRule(@tagName(provider), model);
    }

    pub fn allowsModel(self: *const Served, name: []const u8, model: []const u8) bool {
        const entry = self.of(name) orelse return true;
        const policy = entry.policy orelse return true;
        return connection.allows(policy, model);
    }

    pub fn servesModel(self: *const Served) bool {
        return self.len != 0;
    }

    pub fn route(self: *const Served, name: []const u8) Route {
        return if (self.of(name)) |entry| entry.route else .unserved;
    }

    pub fn protocols(self: *const Served, name: []const u8) Protocols {
        if (self.of(name)) |entry| return switch (entry.route) {
            .key_file, .chatgpt_device, .chatgpt_plan => .authenticated(entry.codec),
            .endpoint, .unserved => .{ .configured = entry.codec },
        };
        return .ofProvider(builtInOf(connection.Name.parse(name) orelse return .{}) orelse return .{});
    }

    pub fn runsTool(self: *const Served, name: []const u8, tool: []const u8) bool {
        if (self.of(name)) |entry| return entry.web_search and std.mem.eql(u8, tool, "web_search");
        const built_in = builtInOf(connection.Name.parse(name) orelse return false) orelse return false;
        return built_in.runsTool(tool);
    }
};

pub fn nameOf(provider: Provider) connection.Name {
    return connection.Name.parse(@tagName(provider)).?;
}

pub fn builtIn(provider: Provider, route: Route) Entry {
    return .{
        .name = nameOf(provider),
        .label = Label.parse(provider.facts().shown).?,
        .route = route,
        .codec = provider.facts().codec,
        .web_search = provider.runsTool("web_search"),
    };
}

pub fn builtInOf(name: connection.Name) ?Provider {
    return std.meta.stringToEnum(Provider, name.slice());
}

pub const Binding = struct {
    provider: ?[]const u8 = null,
    direct: ?Provider = null,

    pub fn builtIn(name: connection.Name) Binding {
        const provider = builtInOf(name) orelse return .{};
        return switch (provider) {
            .codex, .openai, .chatgpt => .{ .provider = "openai", .direct = provider },
        };
    }

    fn configured(policy: *const connection.Connection) Binding {
        const direct = firstParty(policy);
        const owner = policy.models.catalog_provider orelse return direct;
        if (direct.provider) |id| if (std.mem.eql(u8, owner, id)) return direct;
        return .{ .provider = owner };
    }

    fn firstParty(policy: *const connection.Connection) Binding {
        if (official(policy.base_url, provider_name.api_host)) {
            return .{ .provider = "openai", .direct = if (policy.credential == .oauth) .chatgpt else .openai };
        }
        if (official(policy.base_url, provider_name.anthropic_host)) return .{ .provider = "anthropic" };
        if (policy.credential == .@"openai-device" and official(policy.base_url, provider_name.managed_host)) {
            return .{ .provider = "openai", .direct = .codex };
        }
        return .{};
    }

    fn official(url: []const u8, host: []const u8) bool {
        const base = @import("url").parseUrl(url) catch return false;
        return base.scheme == .https and base.port == 443 and std.ascii.eqlIgnoreCase(base.host, host);
    }

    pub fn legacyGateway(url: []const u8) bool {
        return !official(url, provider_name.api_host);
    }
};

pub fn builtIns(route: Route) Served {
    var served: Served = .{};
    inline for (std.enums.values(Provider)) |provider| served.put(builtIn(provider, route)) catch unreachable;
    return served;
}

pub const built_in_names = blk: {
    var names: [std.enums.values(Provider).len]connection.Name = undefined;
    for (std.enums.values(Provider), 0..) |provider, at| names[at] = nameOf(provider);
    break :blk names;
};

pub fn shownOf(served: *const Served, name: *const connection.Name) []const u8 {
    if (served.of(name.slice())) |entry| return entry.label.slice();
    if (builtInOf(name.*)) |provider| return provider.facts().shown;
    return name.slice();
}

pub fn loginOf(name: connection.Name) ?[]const u8 {
    return if (builtInOf(name)) |provider| provider.facts().login else null;
}

test "CM-49 served lookup finds exactly the listed names" {
    var served: Served = .{};
    try std.testing.expect(!served.servesModel());
    try std.testing.expectEqual(@as(?*const Entry, null), served.of("codex"));
    const codex = builtIn(.codex, .endpoint);
    try served.put(codex);
    try served.put(builtIn(.chatgpt, .chatgpt_plan));
    try std.testing.expect(served.servesModel());
    try std.testing.expectEqual(Route.endpoint, served.of("codex").?.route);
    try std.testing.expectEqual(Route.chatgpt_plan, served.of("chatgpt").?.route);
    for ([_][]const u8{ "openai", "cod", "codexx", "Codex", "CHATGPT", "", "chatgpt-" }) |name| {
        try std.testing.expectEqual(@as(?*const Entry, null), served.of(name));
    }
    var full: Served = .{};
    var buffer: [max_served + 1][8]u8 = undefined;
    for (0..max_served) |index| {
        const name = std.fmt.bufPrint(&buffer[index], "c{d}", .{index}) catch unreachable;
        var entry = codex;
        entry.name = connection.Name.parse(name).?;
        try full.put(entry);
    }
    try std.testing.expectEqual(@as(usize, max_served), full.items().len);
    try std.testing.expect(full.of("c15") != null);
    try std.testing.expect(full.of("c16") == null);
    try std.testing.expectError(error.ServedFull, full.put(codex));
    try std.testing.expect(full.of("codex") == null);
}

test "built-in entries carry each provider's codec and web_search" {
    const served = builtIns(.endpoint);
    try std.testing.expectEqual(@as(usize, 3), served.items().len);
    for (std.enums.values(Provider)) |provider| {
        const entry = served.of(@tagName(provider)).?;
        try std.testing.expectEqual(provider.facts().codec, entry.codec);
        try std.testing.expect(entry.web_search);
        try std.testing.expectEqual(Route.endpoint, entry.route);
    }
}

test "catalog follows the preset origin across renames and URL edits unless explicitly mapped" {
    const Fields = struct {
        fn none(_: []const u8) bool {
            return false;
        }
    };
    const Case = struct { preset: []const u8, provider: ?[]const u8, direct: ?Provider = null };
    for ([_]Case{
        .{ .preset = @embedFile("connection_presets/openai.json"), .provider = "openai", .direct = .openai },
        .{ .preset = @embedFile("connection_presets/chatgpt.json"), .provider = "openai", .direct = .chatgpt },
        .{ .preset = @embedFile("connection_presets/chatgpt-device.json"), .provider = "openai", .direct = .codex },
        .{ .preset = @embedFile("connection_presets/anthropic.json"), .provider = "anthropic" },
        .{ .preset = @embedFile("connection_presets/custom.json"), .provider = null },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var policy = (try connection.parse(arena.allocator(), case.preset, Fields.none)).ok;
        policy.name = connection.Name.parse("renamed").?;
        var route: Served = .{};
        var entry = builtIn(.openai, .endpoint);
        entry.name = policy.name;
        entry.policy = &policy;
        try route.put(entry);
        try std.testing.expectEqualDeep(case.provider, route.catalogProvider("renamed"));
        try std.testing.expectEqual(case.direct, route.binding("renamed").direct);
        try std.testing.expectEqual(if (case.direct == .openai) catalog.ImageCostRule.gpt41_auto else null, route.imageCostRule("renamed", "gpt-4.1"));
        try std.testing.expectEqual(if (case.direct == .openai) catalog.ImageCostRule.astra_auto else null, route.imageCostRule("renamed", "gpt-6-astra"));
        policy.models.catalog_provider = "wafer.ai";
        try std.testing.expectEqual(null, route.imageCostRule("renamed", "gpt-4.1"));
        try std.testing.expectEqualStrings("wafer.ai", Binding.configured(&policy).provider.?);
        policy.models.catalog_provider = null;
        for ([_][]const u8{ "https://api.openai.com.example/v1", "https://api.anthropic.com:8443/v1", "https://proxy.example/api.openai.com/v1" }) |base| {
            policy.base_url = base;
            try std.testing.expectEqual(null, Binding.configured(&policy).provider);
        }
    }
}

test "configured gateways shadow built-in catalogs even while unserved" {
    var served: Served = .{};
    for (built_in_names) |name| try std.testing.expectEqualStrings("openai", served.catalogProvider(name.slice()).?);
    try std.testing.expectEqual(null, served.catalogProvider("openai-proxy"));
    try std.testing.expect(served.binding("openai").direct == .openai);
    const name = nameOf(.openai);
    var gateway: connection.Connection = .{
        .name = name,
        .label = "OpenAI",
        .base_url = "http://localhost:42069/v1",
        .credential = .none,
        .headers = &.{},
        .refusals = &.{},
        .formats = &.{.{ .family = .responses, .dialect = .@"openai-responses/2", .web_search = true }},
        .assign = &.{},
        .models = .{ .list = .openai, .allow = &.{ "one", "family-*" } },
    };
    var entry = builtIn(.openai, .endpoint);
    entry.policy = &gateway;
    try served.put(entry);
    try std.testing.expectEqual(null, served.catalogProvider("openai"));
    try std.testing.expect(served.binding("openai").direct == null);
    gateway.models.catalog_provider = "openai";
    try std.testing.expect(served.binding("openai").direct == null);
    gateway.models.catalog_provider = "other";
    try std.testing.expectEqualStrings("other", served.catalogProvider("openai").?);
    try std.testing.expect(served.allowsModel("openai", "one"));
    try std.testing.expect(served.allowsModel("openai", "family-two"));
    try std.testing.expect(!served.allowsModel("openai", "two"));
    served.len = 0;
    var configured = [_]connection.Connections.Entry{.{ .value = gateway, .document = .{} }};
    served.configured = &configured;
    try std.testing.expectEqualStrings("other", served.catalogProvider("openai").?);
    configured[0].value.models.catalog_provider = null;
    try std.testing.expectEqual(null, served.catalogProvider("openai"));
    configured[0].value.base_url = "https://API.ANTHROPIC.COM:443/v1/";
    try std.testing.expectEqualStrings("anthropic", served.catalogProvider("openai").?);
}

test "CM-64 connection display labels preserve precedence and borrowed lifetime" {
    var served: Served = .{};
    var codex_entry = builtIn(.codex, .endpoint);
    codex_entry.label = Label.parse("Device route").?;
    try served.put(codex_entry);
    try served.put(.{ .name = connection.Name.parse("alpha").?, .label = Label.parse("Alpha Gateway").?, .route = .key_file, .codec = .@"openai-responses/3", .web_search = false });
    const alpha = connection.Name.parse("alpha").?;
    const codex = connection.Name.parse("codex").?;
    const openai = connection.Name.parse("openai").?;
    var beta = connection.Name.parse("beta").?;
    try std.testing.expectEqualStrings("Alpha Gateway", shownOf(&served, &alpha));
    const served_label = shownOf(&served, &codex);
    try std.testing.expectEqualStrings("Device route", served_label);
    try std.testing.expectEqual(@intFromPtr(served.of("codex").?.label.slice().ptr), @intFromPtr(served_label.ptr));
    try std.testing.expectEqualStrings("OpenAI", shownOf(&served, &openai));
    const fallback = shownOf(&served, &beta);
    try std.testing.expectEqualStrings("beta", fallback);
    try std.testing.expectEqual(@intFromPtr(beta.slice().ptr), @intFromPtr(fallback.ptr));
    beta.bytes[0] = 'B';
    try std.testing.expectEqualStrings("Beta", fallback);
}

test "CM-65 connection login lookup returns only built-in commands" {
    const Expected = std.enums.EnumArray(Provider, []const u8);
    const expected = Expected.init(.{
        .codex = "rui auth login chatgpt --device-code",
        .chatgpt = "rui auth login chatgpt",
        .openai = "rui auth login openai",
    });
    for (std.enums.values(Provider)) |provider| {
        try std.testing.expectEqualStrings(expected.get(provider), loginOf(connection.Name.parse(@tagName(provider)).?).?);
    }
    for ([_][]const u8{ "alpha", "beta" }) |name| {
        try std.testing.expectEqual(@as(?[]const u8, null), loginOf(connection.Name.parse(name).?));
    }
}

test "Persistent protocol follows the served route rather than the connection name" {
    const model = "gpt-6.3-astra";
    const Case = struct { route: Route, configured: Codec, selected: Codec };
    const cases = [_]Case{
        .{ .route = .chatgpt_device, .configured = .@"openai-responses/2", .selected = .@"openai-client-clock/1" },
        .{ .route = .key_file, .configured = .@"openai-responses/1", .selected = .@"openai-client-clock/1" },
        .{ .route = .key_file, .configured = .@"openai-responses/2", .selected = .@"openai-client-clock/1" },
        .{ .route = .key_file, .configured = .@"openai-responses/3", .selected = .@"openai-plan-clock/1" },
        .{ .route = .chatgpt_plan, .configured = .@"openai-responses/3", .selected = .@"openai-plan-clock/1" },
    };
    for (cases) |case| {
        var served: Served = .{};
        try served.put(.{ .name = nameOf(.openai), .label = .{}, .route = case.route, .codec = case.configured, .web_search = false });
        const protocols = served.protocols("openai");
        try std.testing.expectEqual(case.selected, protocols.creation(model, .persistent).?);
        try std.testing.expectEqual(case.configured, protocols.creation(model, .high).?);
        try std.testing.expectEqual(case.configured, protocols.creation("another-model", .persistent).?);
        for (cases) |old| try std.testing.expectEqual(old.selected == case.selected, protocols.servesSaved(old.selected));
        served.entries[0].route = .endpoint;
        try std.testing.expect(!served.protocols("openai").servesSaved(case.selected));
    }
}
