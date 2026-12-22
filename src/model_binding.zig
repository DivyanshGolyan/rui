const std = @import("std");
const connection = @import("connection.zig");
const provider_name = @import("provider_name.zig");
const Provider = provider_name.Provider;

// OpenAI images and vision guide, checked 2026-11-18: these rules apply to auto detail
// on the API route only. https://developers.openai.com/api/docs/guides/images-vision.md
pub const ImageCostRule = enum { astra_auto, gpt41_auto };

pub const Binding = struct {
    provider: ?[]const u8 = null,
    direct: ?Provider = null,
    policy: ?*const connection.Connection = null,
    tools: []const []const u8 = &.{},

    pub const Route = struct {
        configured: ?*const connection.Connection,
        active: ?*const connection.Connection,
        preset: ?Provider,
        tools: []const []const u8,
    };

    pub fn resolve(route: Route) Binding {
        var result: Binding = if (route.configured) |policy| configured(policy) else if (route.preset) |provider| adapter(provider) else .{};
        result.policy = route.active;
        result.tools = route.tools;
        return result;
    }

    pub fn allowsModel(self: Binding, model: []const u8) bool {
        return connection.allows(self.policy orelse return true, model);
    }

    pub fn runsTool(self: Binding, codec: connection.Codec, tool: []const u8) bool {
        if (std.mem.eql(u8, tool, "web_search")) {
            const family = connection.codecFamily(codec);
            if (self.policy) |policy| return (policy.endpointFor(family) orelse return false).web_search;
            if (family != .responses) return false;
        }
        for (self.tools) |name| if (std.mem.eql(u8, name, tool)) return true;
        return false;
    }

    pub fn imageCostRule(self: Binding, model: []const u8) ?ImageCostRule {
        if (self.direct != .openai) return null;
        if (std.mem.eql(u8, model, "gpt-6-astra")) return .astra_auto;
        if (std.mem.eql(u8, model, "gpt-4.1")) return .gpt41_auto;
        return null;
    }

    fn adapter(provider: Provider) Binding {
        return .{ .provider = provider.facts().catalog_provider, .direct = provider };
    }

    fn configured(policy: *const connection.Connection) Binding {
        const direct = firstParty(policy);
        const owner = policy.models.catalog_provider orelse return direct;
        if (direct.provider) |id| if (std.mem.eql(u8, owner, id)) return direct;
        return .{ .provider = owner };
    }

    fn firstParty(policy: *const connection.Connection) Binding {
        if (official(policy.base_url, provider_name.api_host)) {
            return adapter(if (policy.credential == .oauth) .chatgpt else .openai);
        }
        if (official(policy.base_url, provider_name.anthropic_host)) return .{ .provider = "anthropic" };
        if (policy.credential == .@"openai-device" and official(policy.base_url, provider_name.managed_host)) {
            return adapter(.codex);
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

test "image cost facts are exact and provider qualified" {
    const api = Binding.adapter(.openai);
    try std.testing.expectEqual(ImageCostRule.astra_auto, api.imageCostRule("gpt-6-astra").?);
    try std.testing.expectEqual(ImageCostRule.gpt41_auto, api.imageCostRule("gpt-4.1").?);
    for ([_]Provider{ .codex, .chatgpt }) |provider| {
        try std.testing.expect(Binding.adapter(provider).imageCostRule("gpt-6-astra") == null);
        try std.testing.expect(Binding.adapter(provider).imageCostRule("gpt-4.1") == null);
    }
    try std.testing.expect(api.imageCostRule("gpt-4.1-mini") == null);
    try std.testing.expect(api.imageCostRule("GPT-6-ASTRA") == null);
}
