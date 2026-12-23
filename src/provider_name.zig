const std = @import("std");

pub const managed_host = "chatgpt.com";
pub const api_host = "api.openai.com";
pub const anthropic_host = "api.anthropic.com";
pub const managed_endpoint = "https://" ++ managed_host ++ "/backend-api/codex/responses";
pub const api_base_url = "https://" ++ api_host ++ "/v1";
pub const api_endpoint = api_base_url ++ "/responses";

const device_title = "ChatGPT (device code)";

pub const Provider = enum {
    codex,
    openai,
    chatgpt,

    pub fn runsTool(self: Provider, name: []const u8) bool {
        for (self.facts().runs_tools) |tool| if (std.mem.eql(u8, tool, name)) return true;
        return false;
    }

    pub fn facts(self: Provider) Facts {
        return switch (self) {
            .codex => .{ .catalog_provider = "openai", .endpoint = managed_endpoint, .codec = .@"openai-responses/2", .shown = device_title, .sign_in_title = device_title, .sign_in = "ChatGPT", .credential = .sign_in, .login = "rui auth login chatgpt --device-code", .model_list = .catalog, .usage = null, .runs_tools = &.{"web_search"}, .same_account = .chatgpt },
            .openai => .{ .catalog_provider = "openai", .endpoint = api_endpoint, .codec = .@"openai-responses/2", .shown = "OpenAI", .sign_in = "API key", .credential = .api_key, .login = "rui auth login openai", .model_list = .live, .usage = null, .runs_tools = &.{"web_search"}, .same_account = null },
            .chatgpt => .{ .catalog_provider = "openai", .endpoint = api_endpoint, .codec = .@"openai-responses/3", .shown = "ChatGPT", .sign_in_title = "ChatGPT (browser)", .sign_in = "ChatGPT", .credential = .sign_in, .login = "rui auth login chatgpt", .model_list = .live, .usage = "Manage usage: https://chatgpt.com/settings/usage", .runs_tools = &.{"web_search"}, .same_account = .codex },
        };
    }
};

pub const Facts = struct {
    catalog_provider: []const u8,
    endpoint: []const u8,
    codec: Codec,
    shown: []const u8,
    sign_in_title: ?[]const u8 = null,
    sign_in: []const u8,
    credential: Credential,
    login: []const u8,
    model_list: ModelList,
    usage: ?[]const u8,
    runs_tools: []const []const u8,
    same_account: ?Provider,

    pub const Credential = enum { sign_in, api_key };
    pub const ModelList = enum { catalog, live };
};

pub const Codec = enum {
    @"openai-responses/1",
    @"openai-responses/2",
    @"openai-responses/3",
    @"anthropic-messages/1",
    @"open-responses/1",
    @"openai-chat-completions/1",
    @"openai-client-clock/1",
    @"openai-plan-clock/1",

    pub fn clientClock(self: Codec) bool {
        return self == .@"openai-client-clock/1" or self == .@"openai-plan-clock/1";
    }

    pub fn reasonsPersistently(self: Codec) bool {
        return switch (self) {
            .@"openai-responses/1", .@"openai-responses/2", .@"openai-client-clock/1", .@"openai-plan-clock/1" => true,
            .@"openai-responses/3", .@"anthropic-messages/1", .@"open-responses/1", .@"openai-chat-completions/1" => false,
        };
    }
};

test "every OpenAI provider runs web_search, and none runs bash" {
    for (std.enums.values(Provider)) |provider| {
        try std.testing.expect(provider.runsTool("web_search"));
        try std.testing.expect(!provider.runsTool("bash"));
    }
}

test "every provider's name reads apart, its sign-in reads the same exactly within its account, and its login is a terminal command" {
    for (std.enums.values(Provider), 0..) |provider, at| {
        const facts = provider.facts();
        for (std.enums.values(Provider)[at + 1 ..]) |other| {
            const other_facts = other.facts();
            const one_account = facts.same_account == other;
            try std.testing.expectEqual(one_account, std.mem.eql(u8, facts.sign_in, other_facts.sign_in));
            try std.testing.expect(!std.mem.eql(u8, facts.shown, other_facts.shown));
            try std.testing.expect(!std.mem.eql(u8, facts.login, other_facts.login));
        }
        try std.testing.expect(std.mem.startsWith(u8, facts.login, "rui auth login "));
        try std.testing.expect(std.ascii.findIgnoreCase(facts.sign_in, "codex") == null);
        try std.testing.expect(std.ascii.findIgnoreCase(facts.shown, "codex") == null);
    }
    try std.testing.expectEqualStrings("ChatGPT", Provider.codex.facts().sign_in);
    try std.testing.expectEqualStrings("ChatGPT (device code)", Provider.codex.facts().shown);
    try std.testing.expectEqualStrings("ChatGPT", Provider.chatgpt.facts().sign_in);
    try std.testing.expectEqualStrings("API key", Provider.openai.facts().sign_in);
    try std.testing.expectEqualStrings("rui auth login chatgpt --device-code", Provider.codex.facts().login);
    try std.testing.expectEqualStrings("rui auth login chatgpt", Provider.chatgpt.facts().login);
    try std.testing.expectEqualStrings("rui auth login openai", Provider.openai.facts().login);
}

test "two providers share an account only as each other's, and only as sign-ins" {
    for (std.enums.values(Provider)) |provider| {
        const other = provider.facts().same_account orelse continue;
        try std.testing.expect(other != provider);
        try std.testing.expectEqual(@as(?Provider, provider), other.facts().same_account);
        try std.testing.expectEqual(Facts.Credential.sign_in, provider.facts().credential);
        try std.testing.expectEqual(Facts.Credential.sign_in, other.facts().credential);
    }
    try std.testing.expectEqual(@as(?Provider, .chatgpt), Provider.codex.facts().same_account);
    try std.testing.expectEqual(@as(?Provider, .codex), Provider.chatgpt.facts().same_account);
    try std.testing.expectEqual(@as(?Provider, null), Provider.openai.facts().same_account);
}

test "every provider owns an HTTPS endpoint" {
    for (std.enums.values(Provider)) |provider| {
        try std.testing.expect(std.mem.startsWith(u8, provider.facts().endpoint, "https://"));
        try std.testing.expect(std.mem.endsWith(u8, provider.facts().endpoint, "/responses"));
    }
}
