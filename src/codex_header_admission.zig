const std = @import("std");
const credential_policy = @import("codex_credential_policy.zig");
const endpoint_value = @import("endpoint_value.zig");
const provider_name = @import("provider_name.zig");
const usage_fetch = @import("usage_fetch.zig");

pub fn responsesBase(responses: []const u8) ?[]const u8 {
    return std.mem.cutSuffix(u8, responses, "/responses");
}

pub const api_models_endpoint = responsesBase(provider_name.api_endpoint).? ++ "/models";
pub const managed_usage_endpoint = usage_fetch.managedUrl(provider_name.managed_endpoint);

pub const Device = struct {
    target: []const u8,
    ca_file: ?[]const u8,
    issuer: bool,
    access: []const u8,
    account_id: []const u8,
};

pub fn admitDevice(device: Device) !void {
    if (device.issuer) {
        if (!oneOf(device.target, .{ provider_name.managed_endpoint, managed_usage_endpoint })) return error.ManagedEndpointMismatch;
    } else if (!endpoint_value.fixtureEndpoint(device.target, device.ca_file) or
        !std.mem.eql(u8, device.access, credential_policy.fixture_access_token) or
        !std.mem.eql(u8, device.account_id, credential_policy.fixture_account_id))
        return error.InvalidManagedFixture;
    if (!credential_policy.safeAscii(device.access) or !credential_policy.safeAscii(device.account_id)) return error.InvalidCredentialHeader;
}

pub const Plan = struct {
    target: []const u8,
    ca_file: ?[]const u8,
    issuer: bool,
    access: []const u8,
    client_id: []const u8,
};

pub fn admitPlan(plan: Plan) !void {
    if (plan.issuer) {
        if (!oneOf(plan.target, .{ provider_name.api_endpoint, api_models_endpoint })) return error.ManagedEndpointMismatch;
    } else if (!endpoint_value.fixtureEndpoint(plan.target, plan.ca_file) or
        !std.mem.eql(u8, plan.client_id, credential_policy.fixture_client_id))
        return error.InvalidManagedFixture;
    if (!credential_policy.safeAscii(plan.access)) return error.InvalidCredentialHeader;
}

fn oneOf(target: []const u8, allowed: [2][]const u8) bool {
    return std.mem.eql(u8, target, allowed[0]) or std.mem.eql(u8, target, allowed[1]);
}

test "a device sign-in sends its credential to ChatGPT's responses and usage URLs, or a fixture's" {
    const fixture_access = credential_policy.fixture_access_token;
    const fixture_account = credential_policy.fixture_account_id;
    const Row = struct { target: []const u8, ca_file: ?[]const u8 = null, issuer: bool, access: []const u8 = "device-access", account_id: []const u8 = "device-account", refusal: ?anyerror };
    const rows = [_]Row{
        .{ .target = provider_name.managed_endpoint, .issuer = true, .refusal = null },
        .{ .target = managed_usage_endpoint, .issuer = true, .refusal = null },
        .{ .target = provider_name.api_endpoint, .issuer = true, .refusal = error.ManagedEndpointMismatch },
        .{ .target = api_models_endpoint, .issuer = true, .refusal = error.ManagedEndpointMismatch },
        .{ .target = "https://chatgpt.com/backend-api/wham/usage/x", .issuer = true, .refusal = error.ManagedEndpointMismatch },
        .{ .target = "https://chatgpt.com/backend-api/codex/models", .issuer = true, .refusal = error.ManagedEndpointMismatch },
        .{ .target = "http://chatgpt.com/backend-api/wham/usage", .issuer = true, .refusal = error.ManagedEndpointMismatch },
        .{ .target = "http://127.0.0.1:1/responses", .issuer = true, .access = fixture_access, .account_id = fixture_account, .refusal = error.ManagedEndpointMismatch },
        .{ .target = provider_name.managed_endpoint, .issuer = true, .access = "", .refusal = error.InvalidCredentialHeader },
        .{ .target = provider_name.managed_endpoint, .issuer = true, .account_id = "", .refusal = error.InvalidCredentialHeader },
        .{ .target = provider_name.managed_endpoint, .issuer = true, .access = "a b", .refusal = error.InvalidCredentialHeader },
        .{ .target = provider_name.managed_endpoint, .issuer = true, .account_id = "acct\x7f", .refusal = error.InvalidCredentialHeader },
        .{ .target = "http://127.0.0.1:1/responses", .issuer = false, .access = fixture_access, .account_id = fixture_account, .refusal = null },
        .{ .target = "http://[::1]:1/responses", .issuer = false, .access = fixture_access, .account_id = fixture_account, .refusal = null },
        .{ .target = "https://localhost:1/responses", .ca_file = "/ca.pem", .issuer = false, .access = fixture_access, .account_id = fixture_account, .refusal = null },
        .{ .target = "https://localhost:1/responses", .issuer = false, .access = fixture_access, .account_id = fixture_account, .refusal = error.InvalidManagedFixture },
        .{ .target = provider_name.managed_endpoint, .issuer = false, .access = fixture_access, .account_id = fixture_account, .refusal = error.InvalidManagedFixture },
        .{ .target = "http://127.0.0.1:1/responses", .issuer = false, .account_id = fixture_account, .refusal = error.InvalidManagedFixture },
        .{ .target = "http://127.0.0.1:1/responses", .issuer = false, .access = fixture_access, .refusal = error.InvalidManagedFixture },
    };
    for (rows, 0..) |row, at| {
        errdefer std.debug.print("row {d}\n", .{at});
        const device: Device = .{ .target = row.target, .ca_file = row.ca_file, .issuer = row.issuer, .access = row.access, .account_id = row.account_id };
        if (row.refusal) |refusal| try std.testing.expectError(refusal, admitDevice(device)) else try admitDevice(device);
    }
}

test "a plan sign-in sends its bearer only to OpenAI's API, or a fixture client's" {
    const fixture_client = credential_policy.fixture_client_id;
    const Row = struct { target: []const u8, ca_file: ?[]const u8 = null, issuer: bool, access: []const u8 = "plan-access", client_id: []const u8 = "plan-client", refusal: ?anyerror };
    const rows = [_]Row{
        .{ .target = provider_name.api_endpoint, .issuer = true, .refusal = null },
        .{ .target = api_models_endpoint, .issuer = true, .refusal = null },
        .{ .target = provider_name.managed_endpoint, .issuer = true, .refusal = error.ManagedEndpointMismatch },
        .{ .target = "https://proxy.example/v1/responses", .issuer = true, .refusal = error.ManagedEndpointMismatch },
        .{ .target = "https://proxy.example/v1/models", .issuer = true, .refusal = error.ManagedEndpointMismatch },
        .{ .target = "https://api.openai.com/v1/files", .issuer = true, .refusal = error.ManagedEndpointMismatch },
        .{ .target = "https://api.openai.com/v1/models/x", .issuer = true, .refusal = error.ManagedEndpointMismatch },
        .{ .target = "http://api.openai.com/v1/models", .issuer = true, .refusal = error.ManagedEndpointMismatch },
        .{ .target = "http://127.0.0.1:9/responses", .issuer = true, .client_id = fixture_client, .refusal = error.ManagedEndpointMismatch },
        .{ .target = provider_name.api_endpoint, .issuer = true, .access = "", .refusal = error.InvalidCredentialHeader },
        .{ .target = provider_name.api_endpoint, .issuer = true, .access = "a\tb", .refusal = error.InvalidCredentialHeader },
        .{ .target = provider_name.api_endpoint, .issuer = true, .client_id = "", .refusal = null },
        .{ .target = "http://127.0.0.1:9/responses", .issuer = false, .client_id = fixture_client, .refusal = null },
        .{ .target = "https://localhost:9/responses", .ca_file = "/ca.pem", .issuer = false, .client_id = fixture_client, .refusal = null },
        .{ .target = "https://localhost:9/responses", .issuer = false, .client_id = fixture_client, .refusal = error.InvalidManagedFixture },
        .{ .target = "http://127.0.0.1:9/responses", .issuer = false, .refusal = error.InvalidManagedFixture },
        .{ .target = provider_name.api_endpoint, .issuer = false, .client_id = fixture_client, .refusal = error.InvalidManagedFixture },
        .{ .target = "http://127.0.0.1:9/responses", .issuer = false, .access = "", .client_id = fixture_client, .refusal = error.InvalidCredentialHeader },
    };
    for (rows, 0..) |row, at| {
        errdefer std.debug.print("row {d}\n", .{at});
        const plan: Plan = .{ .target = row.target, .ca_file = row.ca_file, .issuer = row.issuer, .access = row.access, .client_id = row.client_id };
        if (row.refusal) |refusal| try std.testing.expectError(refusal, admitPlan(plan)) else try admitPlan(plan);
    }
}

test "the managed endpoints derive from the responses endpoints" {
    try std.testing.expectEqualStrings("https://api.openai.com/v1/models", api_models_endpoint);
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/wham/usage", managed_usage_endpoint);
    try std.testing.expectEqualStrings("https://a.example/v1", responsesBase("https://a.example/v1/responses").?);
    try std.testing.expectEqual(null, responsesBase("https://a.example/v1/models"));
}
