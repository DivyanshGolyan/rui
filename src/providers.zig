const diagnostic = @import("diagnostic.zig");
const std = @import("std");
const protocol = @import("protocol.zig");
const http = @import("http");
const codecs = @import("codecs.zig");
const api_key = @import("api_key.zig");
const codex_auth = @import("codex_auth.zig");
const codex_credentials = @import("codex_credentials.zig");
const chatgpt_plan_wire = @import("chatgpt_plan_wire.zig");
const model_list = @import("model_list.zig");
const credential_policy = @import("codex_credential_policy.zig");
const provider_transport = @import("provider.zig");
const host_headers = @import("host_headers.zig");
const turn_states = @import("turn_states.zig");
const provider_route = @import("provider_route.zig");
const provider_name = @import("provider_name.zig");
const secret_value = @import("secret_value.zig");
const connection = @import("connection.zig");
const connection_names = @import("connection_names.zig");
const ListingSlot = @import("listing_slot.zig").ListingSlot;
const header_admission = @import("codex_header_admission.zig");

const Provider = protocol.Provider;

pub const managed_endpoint = @import("provider_name.zig").managed_endpoint;

pub const api_endpoint = @import("provider_name.zig").api_endpoint;

pub const Connected = struct {
    pub const max_url_bytes = provider_transport.max_endpoint_bytes;

    allocator: std.mem.Allocator,

    len: usize = 0,
    entries: [connection.max_list]Entry = undefined,

    pub const Entry = struct {
        name: connection.Name,
        label: [connection.max_label_bytes]u8 = undefined,
        label_len: usize = 0,
        formats: provider_transport.Formats = .{},
        list: ?Listing = null,
        key: secret_value.Key = .{},
        access: union(enum) { key, sign_in: SignInKind, none } = .key,
        record_path: [max_record_path_bytes]u8 = undefined,
        record_len: usize = 0,
        fixture: bool = false,

        fn freeUrls(entry: *const Entry, allocator: std.mem.Allocator) void {
            for (std.enums.values(connection.Family)) |family| {
                if (entry.formats.url(family)) |url| allocator.free(url);
            }
        }

        pub fn served(entry: *const Entry, policy: ?*const connection.Connection) Served {
            return .{
                .formats = entry.formats,
                .credential = switch (entry.access) {
                    .sign_in => |kind| switch (kind) {
                        .plan => .{ .chatgpt_plan = .{ .path = entry.record_path[0..entry.record_len] } },
                        .device => .{ .chatgpt_device = .{ .path = entry.record_path[0..entry.record_len], .refresh = if (entry.fixture) .synthetic else .issuer } },
                    },
                    .key => .{ .key_file = .{ .key = entry.key.slice(), .placement = if (policy) |connected| connected.keyPlacement() else .bearer, .fixture = entry.fixture } },
                    .none => .none,
                },
                .label = entry.label[0..entry.label_len],
                .list = entry.list,
                .policy = policy,
            };
        }
    };

    pub const SignInKind = connection.SignIn;
    pub const max_record_path_bytes = 1024;

    pub const Presentation = struct {
        label: []const u8,
        formats: provider_transport.Formats,
        list: ?Listing = null,
    };

    pub const Access = union(enum) {
        key: []const u8,
        sign_in: struct { kind: SignInKind, path: []const u8 },
        none,
    };

    pub fn add(self: *Connected, name: connection.Name, presentation: Presentation, access: Access, fixture: bool) error{ ServedFull, InvalidCredentialPath, OutOfMemory }!void {
        if (self.len == self.entries.len or presentation.label.len > connection.max_label_bytes) return error.ServedFull;
        if (access == .sign_in and access.sign_in.path.len > max_record_path_bytes) return error.InvalidCredentialPath;
        const entry = &self.entries[self.len];
        entry.* = .{ .name = name, .list = presentation.list, .fixture = fixture };
        @memcpy(entry.label[0..presentation.label.len], presentation.label);
        entry.label_len = presentation.label.len;
        errdefer entry.freeUrls(self.allocator);
        for (std.enums.values(connection.Family)) |family| {
            var format = presentation.formats.by_family.get(family) orelse continue;
            if (format.url.len > max_url_bytes) return error.ServedFull;
            format.url = try self.allocator.dupe(u8, format.url);
            entry.formats.put(format);
        }
        entry.access = switch (access) {
            .key => |key| store: {
                @memcpy(entry.key.bytes[0..key.len], key);
                entry.key.len = key.len;
                break :store .key;
            },
            .sign_in => |sign_in| store: {
                @memcpy(entry.record_path[0..sign_in.path.len], sign_in.path);
                entry.record_len = sign_in.path.len;
                break :store .{ .sign_in = sign_in.kind };
            },
            .none => .none,
        };
        self.len += 1;
    }

    pub fn served(self: *const Connected, policy: *const connection.Connection) ?Served {
        for (self.entries[0..self.len]) |*entry| {
            if (entry.name.eql(policy.name)) return entry.served(policy);
        }
        return null;
    }

    pub fn wipe(self: *Connected) void {
        for (self.entries[0..self.len]) |*entry| {
            entry.key.wipe();
            entry.freeUrls(self.allocator);
        }
        self.len = 0;
    }
};

fn connectedFind(connected: *const Connected, provider: Provider) bool {
    for (connected.entries[0..connected.len]) |*entry| if (entry.name.eql(provider_route.nameOf(provider))) return true;
    return false;
}

const no_connected: Connected = .{ .allocator = std.testing.allocator };

pub fn fromSettings(settings: *const @import("host_settings.zig").Settings, connected: *const Connected) Providers {
    var result: Providers = .{ .configured = settings.connections.entries, .ca_file = if (settings.network.ca_file) |*ca| ca.slice() else null };
    for (connected.entries[0..connected.len]) |*entry| {
        var policy: ?*const connection.Connection = null;
        for (settings.connections.entries) |*configured| {
            if (configured.value.name.eql(entry.name)) {
                policy = &configured.value;
                break;
            }
        }
        result.table.set(entry.name, entry.served(policy)) catch unreachable;
    }
    inline for (std.enums.values(Provider)) |named| {
        if (connectedFind(connected, named)) {} else if (@field(settings.providers.entries, @tagName(named))) |*entry| {
            const target = if (entry.endpoint) |*url| url.slice() else endpoint(named);
            const fixture = @import("host_settings.zig").fixtureEndpoint(settings, target);
            const credential: Credential = if (entry.unauthenticated.value) .none else switch (comptime named.facts().credential) {
                .api_key => .{ .key_file = .{ .key = entry.key.value(), .fixture = fixture } },
                .sign_in => switch (named) {
                    .codex => .{ .chatgpt_device = .{ .path = entry.credential_file.?.slice(), .refresh = if (fixture) .synthetic else .issuer } },
                    .chatgpt => .{ .chatgpt_plan = .{ .path = entry.credential_file.?.slice(), .refresh = if (fixture and entry.token_endpoint != null) .{ .fixture_endpoint = entry.token_endpoint.?.slice() } else .issuer } },
                    .openai => unreachable,
                },
            };
            result.table.set(provider_route.nameOf(named), .{
                .formats = .one(.{ .url = target, .codec = named.facts().codec, .web_search = named.runsTool("web_search") }),
                .credential = credential,
                .legacy_gateway = named == .openai and @import("model_binding.zig").Binding.legacyGateway(target),
                .label = named.facts().shown,
                .list = if (named.facts().model_list == .live) credential.listing() else null,
            }) catch unreachable;
        }
    }
    return result;
}

pub const api_models_endpoint = header_admission.api_models_endpoint;
pub const managed_usage_endpoint = header_admission.managed_usage_endpoint;

pub const Authentication = codex_auth.Source;

pub const SignIn = struct {
    path: []const u8,
    refresh: Authentication.RefreshTarget = .issuer,

    fn source(self: SignIn, wire: codex_auth.Wire) Authentication {
        return .{ .path = self.path, .wire = wire, .refresh = self.refresh };
    }
};

pub fn acquire(source: Authentication, io: std.Io, lease: *Lease, evidence: *diagnostic.Evidence) !void {
    try codex_auth.acquireInto(io, source, lease, evidence);
}

pub fn refresh(source: Authentication, io: std.Io, generation: u64, evidence: *diagnostic.Evidence) !bool {
    return codex_auth.forceRefresh(io, source, generation, evidence);
}

pub const Lease = codex_credentials.Lease;

pub fn leaseFailureCode(err: anyerror) []const u8 {
    return codex_auth.failureCode(err);
}

pub fn leaseUnreachable(err: anyerror) bool {
    return err == error.RefreshUnreachable;
}

pub fn acceptsOutputSchema(route: protocol.Route) bool {
    return route != .chatgpt_device;
}

pub fn endpoint(provider: Provider) []const u8 {
    return provider.facts().endpoint;
}

pub const responsesBase = header_admission.responsesBase;

pub const Credential = union(enum) {
    none,
    chatgpt_device: SignIn,
    chatgpt_plan: SignIn,
    key_file: struct { key: []const u8, placement: connection.Key.Placement = .bearer, fixture: bool = false },

    pub const Rejection = union(enum) {
        settle,
        refresh_once: Refresh,
        key_rejected,
    };

    pub const Refresh = struct { source: Authentication, generation: u64 };

    pub fn leased(self: Credential) bool {
        return self.signIn() != null;
    }

    pub fn signIn(self: Credential) ?Authentication {
        return switch (self) {
            .none, .key_file => null,
            .chatgpt_device => |sign_in| sign_in.source(.codex_device),
            .chatgpt_plan => |sign_in| sign_in.source(.chatgpt_plan),
        };
    }

    pub fn validate(self: Credential, served_endpoint: []const u8, ca_file: ?[]const u8) !void {
        switch (self) {
            .none => {},
            .chatgpt_device, .chatgpt_plan => try validateAuthenticationEndpoint(served_endpoint, ca_file, self.signIn().?),
            .key_file => |key| try validateKeyEndpoint(served_endpoint, ca_file, key.fixture),
        }
    }

    pub fn fields(self: Credential, served_endpoint: []const u8, ca_file: ?[]const u8, lease: ?*const Lease, shared: *provider_transport.Credentials, headers: *Headers) !void {
        std.debug.assert(self.leased() == (lease != null));
        switch (self) {
            .none => {},
            .chatgpt_device => |sign_in| try headers.initDevice(served_endpoint, ca_file, sign_in, lease.?, shared),
            .chatgpt_plan => |sign_in| try headers.initPlan(served_endpoint, ca_file, sign_in, lease.?, shared),
            .key_file => |key| try headers.initKey(served_endpoint, ca_file, key.key, key.placement, key.fixture, shared),
        }
    }

    pub fn rejection(self: Credential, lease: ?*const Lease) Rejection {
        return switch (self) {
            .none => .settle,
            .chatgpt_device, .chatgpt_plan => .{ .refresh_once = .{ .source = self.signIn().?, .generation = lease.?.record.generation } },
            .key_file => .key_rejected,
        };
    }

    pub fn routingOwner(self: Credential, lease: ?*const Lease) turn_states.TurnStates.Owner {
        return switch (self) {
            .none, .key_file => @splat(0),
            .chatgpt_device, .chatgpt_plan => lease.?.routingOwner(),
        };
    }

    pub fn routingOwnerAfterLeaseFailure(err: anyerror) ?turn_states.TurnStates.Owner {
        return if (err == error.SignedOut) routingOwner(.none, null) else null;
    }

    pub fn listing(self: Credential) ?Listing {
        return switch (self) {
            .none, .chatgpt_device => null,
            .chatgpt_plan => .chatgpt_plan,
            .key_file => .openai,
        };
    }

    pub fn route(self: Credential) protocol.Route {
        return switch (self) {
            .none => .endpoint,
            .chatgpt_device => .chatgpt_device,
            .chatgpt_plan => .chatgpt_plan,
            .key_file => .key_file,
        };
    }
};

pub const Listing = enum {
    openai,
    chatgpt_plan,
    anthropic,

    pub fn parse(self: Listing, scratch: std.mem.Allocator, body: []const u8, out: *model_list.IdBuffer) !model_list.Ids {
        return switch (self) {
            .openai, .anthropic => model_list.parseOpenAi(scratch, body, out),
            .chatgpt_plan => chatgpt_plan_wire.parseModels(scratch, body, out),
        };
    }

    pub fn query(self: Listing) []const u8 {
        return switch (self) {
            .openai, .chatgpt_plan => "",
            .anthropic => "?limit=1000",
        };
    }

    pub fn header(self: Listing) ?http.Field {
        return switch (self) {
            .openai, .chatgpt_plan => null,
            .anthropic => .{ .name = "anthropic-version", .value = codecs.anthropic_version, .borrowed = true },
        };
    }
};

const fixtureEndpoint = @import("endpoint_value.zig").fixtureEndpoint;

fn validateAuthenticationEndpoint(target: []const u8, ca_file: ?[]const u8, authentication: Authentication) !void {
    if (authentication.fixture() and !fixtureEndpoint(target, ca_file))
        return error.InvalidCodexFixtureEndpoint;
    switch (authentication.refresh) {
        .issuer, .synthetic => {},
        .fixture_endpoint => |url| if (!fixtureEndpoint(url, null)) return error.InvalidCodexFixtureEndpoint,
    }
}

const validateKeyEndpoint = @import("endpoint_value.zig").validateKeyEndpoint;

pub const Headers = struct {
    entries: [4 + connection.max_extra_headers]http.Field = undefined,
    length: usize = 0,
    credentials: *provider_transport.Credentials = undefined,
    credential: ?*provider_transport.SharedCredential = null,

    fn initDevice(self: *Headers, target: []const u8, ca_file: ?[]const u8, sign_in: SignIn, credential: *const Lease, shared_credentials: *provider_transport.Credentials) !void {
        const access = credential.record.access_token.slice();
        const account_id = credential.record.account_id.slice();
        try header_admission.admitDevice(.{ .target = target, .ca_file = ca_file, .issuer = sign_in.refresh == .issuer, .access = access, .account_id = account_id });
        const shared = try shared_credentials.share(access, account_id);
        self.credentials = shared_credentials;
        self.credential = shared;
        self.entries[0..3].* = .{
            .{ .name = "authorization", .value = shared.headerValue(.bearer), .sensitive = true, .borrowed = true },
            .{ .name = "chatgpt-account-id", .value = shared.accountId(), .sensitive = true, .borrowed = true },
            .{ .name = "user-agent", .value = @import("build_identity.zig").userAgent(), .borrowed = true },
        };
        self.length = 3;
        if (credential.record.fedramp) {
            self.entries[self.length] = .{ .name = "x-openai-fedramp", .value = "true", .borrowed = true };
            self.length += 1;
        }
    }

    fn initPlan(self: *Headers, target: []const u8, ca_file: ?[]const u8, sign_in: SignIn, credential: *const Lease, shared_credentials: *provider_transport.Credentials) !void {
        const access = credential.record.access_token.slice();
        try header_admission.admitPlan(.{ .target = target, .ca_file = ca_file, .issuer = sign_in.refresh == .issuer, .access = access, .client_id = credential.record.client_id.slice() });
        const shared = try shared_credentials.share(access, "");
        self.credentials = shared_credentials;
        self.credential = shared;
        self.entries[0..2].* = .{
            .{ .name = "authorization", .value = shared.headerValue(.bearer), .sensitive = true, .borrowed = true },
            .{ .name = "user-agent", .value = @import("build_identity.zig").userAgent(), .borrowed = true },
        };
        self.length = 2;
    }

    fn initKey(self: *Headers, target: []const u8, ca_file: ?[]const u8, key: []const u8, placement: connection.Key.Placement, fixture: bool, shared_credentials: *provider_transport.Credentials) !void {
        try validateKeyEndpoint(target, ca_file, fixture);
        if (!api_key.valid(key)) return error.InvalidCredentialHeader;
        const shared = try shared_credentials.share(key, "");
        self.credentials = shared_credentials;
        self.credential = shared;
        self.entries[0..2].* = .{
            switch (placement) {
                .bearer => .{ .name = "authorization", .value = shared.headerValue(placement), .sensitive = true, .borrowed = true },
                .@"x-api-key" => .{ .name = "x-api-key", .value = shared.headerValue(placement), .sensitive = true, .borrowed = true },
            },
            .{ .name = "user-agent", .value = @import("build_identity.zig").userAgent(), .borrowed = true },
        };
        self.length = 2;
    }

    fn add(self: *Headers, field: http.Field) void {
        self.entries[self.length] = field;
        self.length += 1;
    }

    fn addExtra(self: *Headers, extra: []const connection.Header) error{UnservedHeader}!void {
        if (extra.len > connection.max_extra_headers) return error.UnservedHeader;
        for (extra) |header| {
            const value = switch (header.from) {
                .literal => |text| text,
                .claim => return error.UnservedHeader,
            };
            self.entries[self.length] = .{ .name = header.name, .value = value, .borrowed = true };
            self.length += 1;
        }
    }

    pub fn fields(self: *const Headers) []const http.Field {
        return self.entries[0..self.length];
    }

    pub fn takeCredential(self: *Headers) ?*provider_transport.SharedCredential {
        defer self.credential = null;
        return self.credential;
    }

    pub fn deinit(self: *Headers) void {
        if (self.credential) |shared| self.credentials.release(shared);
        self.* = undefined;
    }
};

pub const Served = struct {
    formats: provider_transport.Formats,
    credential: Credential,
    label: []const u8 = "",
    list: ?Listing = null,
    legacy_gateway: bool = false,
    policy: ?*const connection.Connection = null,

    pub const ModelDiscovery = struct {
        listing: Listing,
        base: []const u8,

        pub fn url(self: ModelDiscovery, allocator: std.mem.Allocator) ![]u8 {
            return std.fmt.allocPrint(allocator, "{s}/models{s}", .{ self.base, self.listing.query() });
        }
    };

    pub fn validate(self: *const Served, ca_file: ?[]const u8) !void {
        for (std.enums.values(connection.Family)) |family| {
            const target = self.formats.url(family) orelse continue;
            try provider_transport.validateEndpoint(target);
            try self.credential.validate(target, ca_file);
        }
    }

    pub fn modelDiscovery(self: *const Served) ?ModelDiscovery {
        return .{
            .listing = self.list orelse return null,
            .base = if (self.policy) |own| std.mem.trimEnd(u8, own.base_url, "/") else legacy: {
                const format = self.formats.only();
                break :legacy std.mem.cutSuffix(u8, format.url, format.family().defaultPath()) orelse return null;
            },
        };
    }

    pub fn requestUrl(self: *const Served, codec: connection.Codec) error{IncompatibleConnection}![]const u8 {
        return self.formats.url(connection.codecFamily(codec)) orelse error.IncompatibleConnection;
    }

    pub fn requestHeaders(self: *const Served, codec: connection.Codec, ca_file: ?[]const u8, lease: ?*const Lease, shared: *provider_transport.Credentials, headers: *Headers) !void {
        try self.headersForUrl(try self.requestUrl(codec), ca_file, lease, shared, headers);
    }

    fn headersForUrl(self: *const Served, url: []const u8, ca_file: ?[]const u8, lease: ?*const Lease, shared: *provider_transport.Credentials, headers: *Headers) !void {
        try self.credential.fields(url, ca_file, lease, shared, headers);
        if (self.policy) |own| try headers.addExtra(own.headers);
    }

    pub fn listingHeaders(self: *const Served, url: []const u8, ca_file: ?[]const u8, lease: ?*const Lease, shared: *provider_transport.Credentials, headers: *Headers) !void {
        try self.headersForUrl(url, ca_file, lease, shared, headers);
        if (self.modelDiscovery()) |discovery| if (discovery.listing.header()) |field| headers.add(field);
    }
};

pub const none: Providers = .{};

pub const Providers = struct {
    configured: []const connection.Connections.Entry = &.{},
    table: connection_names.NameArray(Served) = .{},
    ca_file: ?[]const u8 = null,

    pub fn get(self: *const Providers, name: connection.Name) ?*const Served {
        return self.table.find(name);
    }

    pub fn serving(self: *const Providers, name: connection.Name, codec: connection.Codec) error{ SessionDamaged, IncompatibleConnection }!*const Served {
        const found = self.get(name) orelse return error.SessionDamaged;
        _ = try found.requestUrl(codec);
        return found;
    }

    pub fn any(self: *const Providers) bool {
        return self.table.len != 0;
    }

    pub fn proxyRefusal(self: *const Providers, allocator: std.mem.Allocator) error{ OutOfMemory, SystemResources }!?[]const u8 {
        if (!self.any()) return null;
        const proxy = http.proxyFromEnvironment() orelse return null;
        http.checkProxy(allocator, proxy) catch |err| return switch (err) {
            error.HttpsProxySchemeUnsupported => "names a scheme other than http://",
            error.HttpsProxyInvalid => "is not a usable proxy URL",
            error.OutOfMemory, error.SystemResources => |other| other,
        };
        return null;
    }

    pub fn anySignIn(self: *const Providers) bool {
        for (self.table.values[0..self.table.len]) |value| if (value.credential.leased()) return true;
        return false;
    }

    pub fn served(self: *const Providers) protocol.Served {
        var out: protocol.Served = .{ .configured = self.configured };
        for (self.table.names[0..self.table.len], self.table.values[0..self.table.len]) |name, value| {
            out.put(.{
                .name = name,
                .label = provider_route.Label.parse(value.label).?,
                .route = value.credential.route(),
                .formats = if (value.policy) |policy| .{ .policy = policy } else legacy: {
                    const format = value.formats.only();
                    break :legacy .{ .fixed = .{ .codec = format.codec, .web_search = format.web_search } };
                },
                .legacy_gateway = value.legacy_gateway,
            }) catch unreachable;
        }
        return out;
    }

    pub const Listed = struct { name: connection.Name, served: *const Served };

    pub fn listingSlot(self: *const Providers, name: connection.Name) ?ListingSlot {
        for (self.table.names[0..self.table.len], 0..) |one, index| if (one.eql(name)) return .ofConnection(index);
        return null;
    }

    pub fn listed(self: *const Providers, slot: ListingSlot) ?Listed {
        const index = slot.connectionIndex() orelse return null;
        if (index >= self.table.len) return null;
        const entry = &self.table.values[index];
        if (entry.modelDiscovery() == null) return null;
        return .{ .name = self.table.names[index], .served = entry };
    }

    pub fn liveList(self: *const Providers, name: connection.Name) ?*const Served {
        const found = self.listed(self.listingSlot(name) orelse return null) orelse return null;
        return found.served;
    }

    pub fn liveLists(self: *const Providers) usize {
        var count: usize = 0;
        for (0..self.table.len) |index| count += @intFromBool(self.listed(.ofConnection(index)) != null);
        return count;
    }

    pub fn serves(self: *const Providers, name: connection.Name) bool {
        return self.get(name) != null;
    }
};

fn testRecord(account_id: []const u8, fedramp: bool, access: []const u8, generation: u64) !codex_credentials.Record {
    var record: codex_credentials.Record = .{
        .generation = generation,
        .account_id = .{},
        .fedramp = fedramp,
        .id_token = .{},
        .access_token = .{},
        .refresh_token = .{},
        .expires_at = 0,
        .refreshed_at = 0,
    };
    try record.account_id.set(account_id);
    try record.access_token.set(access);
    return record;
}

test "a key goes in the header its placement names, and an Anthropic listing asks for every model with its version" {
    var credentials: provider_transport.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const cases = [_]struct { placement: connection.Key.Placement, name: []const u8, value: []const u8 }{
        .{ .placement = .bearer, .name = "authorization", .value = "Bearer sk-ant-test" },
        .{ .placement = .@"x-api-key", .name = "x-api-key", .value = "sk-ant-test" },
    };
    for (cases) |case| {
        const served: Served = .{ .formats = .one(.{ .url = "https://api.anthropic.example/v1/messages", .codec = .@"anthropic-messages/1" }), .list = .anthropic, .credential = .{ .key_file = .{ .key = "sk-ant-test", .placement = case.placement } } };
        const discovery = served.modelDiscovery().?;
        const url = try discovery.url(std.testing.allocator);
        defer std.testing.allocator.free(url);
        try std.testing.expectEqualStrings("https://api.anthropic.example/v1/models?limit=1000", url);
        var headers: Headers = .{};
        defer headers.deinit();
        try served.listingHeaders(url, null, null, &credentials, &headers);
        const fields = headers.fields();
        try std.testing.expectEqual(@as(usize, 3), fields.len);
        try std.testing.expectEqualStrings(case.name, fields[0].name);
        try std.testing.expectEqualStrings(case.value, fields[0].value);
        try std.testing.expect(fields[0].sensitive);
        try std.testing.expectEqualStrings("anthropic-version", fields[2].name);
        try std.testing.expectEqualStrings(codecs.anthropic_version, fields[2].value);
    }
}

test "a connection's literal headers follow its credential's, claims and overflow are refused, codec headers are host-owned" {
    var credentials: provider_transport.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const mine = [_]connection.Header{
        .{ .name = "x-team", .from = .{ .literal = "payments" } },
        .{ .name = "x-region", .from = .{ .literal = "in" } },
    };
    var served: Served = .{ .formats = .testingResponses("https://gateway.example/v1/responses"), .credential = .{ .key_file = .{ .key = "sk-test", .fixture = false } } };
    var own: connection.Connection = undefined;
    own.headers = &mine;
    served.policy = &own;
    {
        var headers: Headers = .{};
        defer headers.deinit();
        try served.requestHeaders(.@"openai-responses/2", null, null, &credentials, &headers);
        const entries = headers.fields();
        try std.testing.expectEqual(@as(usize, 4), entries.len);
        try std.testing.expectEqualStrings("authorization", entries[0].name);
        try std.testing.expectEqualStrings("x-team", entries[2].name);
        try std.testing.expectEqualStrings("payments", entries[2].value);
        try std.testing.expectEqualStrings("x-region", entries[3].name);
    }
    const claim = [_]connection.Header{.{ .name = "x-id", .from = .{ .claim = "account_id" } }};
    own.headers = &claim;
    {
        var headers: Headers = .{};
        defer headers.deinit();
        try std.testing.expectError(error.UnservedHeader, served.requestHeaders(.@"openai-responses/2", null, null, &credentials, &headers));
    }
    const too_many: [connection.max_extra_headers + 1]connection.Header = @splat(.{ .name = "x-a", .from = .{ .literal = "a" } });
    own.headers = &too_many;
    {
        var headers: Headers = .{};
        defer headers.deinit();
        try std.testing.expectError(error.UnservedHeader, served.requestHeaders(.@"openai-responses/2", null, null, &credentials, &headers));
    }
    inline for (.{ @import("codecs/responses.zig").RequestHeader, @import("codecs/messages.zig").RequestHeader }) |Names| {
        for (std.enums.values(Names)) |name| try std.testing.expect(host_headers.reservedForConnection(@tagName(name)));
    }
}

test "an API key goes only over https or to a loopback fixture, with no account" {
    var credentials: provider_transport.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const own = "https://api.openai.com/v1/responses";
    {
        var headers: Headers = .{};
        defer headers.deinit();
        try headers.initKey(own, null, "sk-test", .bearer, false, &credentials);
        const entries = headers.fields();
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expectEqualStrings("authorization", entries[0].name);
        try std.testing.expectEqualStrings("Bearer sk-test", entries[0].value);
        try std.testing.expect(entries[0].sensitive);
        try std.testing.expectEqualStrings("user-agent", entries[1].name);
        for (entries) |entry| try std.testing.expect(provider_transport.hostField(entry.name));
    }
    {
        var headers: Headers = .{};
        defer headers.deinit();
        try headers.initKey("http://127.0.0.1:9/responses", null, "sk-test", .bearer, true, &credentials);
    }
    var refused: Headers = .{};
    try std.testing.expectError(error.InsecureKeyEndpoint, refused.initKey("http://127.0.0.1:9/responses", null, "sk-test", .bearer, false, &credentials));
    try std.testing.expectError(error.InvalidKeyFixtureEndpoint, refused.initKey(own, null, "sk-test", .bearer, true, &credentials));
    try std.testing.expectError(error.InvalidCredentialHeader, refused.initKey(own, null, "sk test", .bearer, false, &credentials));
    try std.testing.expectEqual(@as(?*provider_transport.SharedCredential, null), credentials.head);
}

test "ChatGPT headers carry the credential, user-agent and FedRAMP fields" {
    var credential: Lease = undefined;
    var credentials: provider_transport.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    for ([_]bool{ false, true }) |fedramp| {
        credential.record = try testRecord(codex_auth.fixture_account_id, fedramp, codex_auth.fixture_access_token, 1);
        {
            var headers: Headers = .{};
            defer headers.deinit();
            try headers.initDevice("http://127.0.0.1:1/responses", null, .{ .path = "unused", .refresh = .synthetic }, &credential, &credentials);
            const entries = headers.fields();
            var fedramp_found = false;
            for (entries) |entry| {
                // HTTP/2: requires field names lowercase.
                for (entry.name) |byte| try std.testing.expect(!std.ascii.isUpper(byte));
                try std.testing.expectEqual(std.mem.eql(u8, entry.name, "authorization") or
                    std.mem.eql(u8, entry.name, "chatgpt-account-id"), entry.sensitive);
                if (std.mem.eql(u8, entry.name, "x-openai-fedramp")) fedramp_found = std.mem.eql(u8, entry.value, "true");
                if (std.mem.eql(u8, entry.name, "authorization"))
                    try std.testing.expectEqualStrings("Bearer " ++ codex_auth.fixture_access_token, entry.value);
                try std.testing.expect(provider_transport.hostField(entry.name));
            }
            for (entries) |entry| try std.testing.expectEqual(entry.name.len + entry.value.len > 16, entry.borrowed);
            const shared = headers.credential.?;
            try std.testing.expectEqualStrings("authorization", entries[0].name);
            try std.testing.expectEqual(shared.headerValue(.bearer).ptr, entries[0].value.ptr);
            try std.testing.expectEqualStrings("chatgpt-account-id", entries[1].name);
            try std.testing.expectEqual(shared.accountId().ptr, entries[1].value.ptr);
            try std.testing.expectEqualStrings("user-agent", entries[2].name);
            if (fedramp) try std.testing.expectEqualStrings("x-openai-fedramp", entries[3].name);
            try std.testing.expectEqual(fedramp, fedramp_found);
            try std.testing.expectEqual(@as(usize, 3) + @intFromBool(fedramp), entries.len);
        }
    }
}

test "each sign-in source says whether it waits for a lease and what a 401 means" {
    var lease: Lease = undefined;
    lease.record = try testRecord(codex_auth.fixture_account_id, false, codex_auth.fixture_access_token, 7);
    const source: Authentication = .{ .path = "/c", .wire = .codex_device, .refresh = .synthetic };
    const signed_in: Credential = .{ .chatgpt_device = .{ .path = "/c", .refresh = .synthetic } };
    const keyed: Credential = .{ .key_file = .{ .key = "sk-test" } };
    try std.testing.expect(signed_in.leased() and !keyed.leased() and !Credential.leased(.none));
    try std.testing.expectEqual(Credential.Rejection{ .refresh_once = .{ .source = source, .generation = 7 } }, signed_in.rejection(&lease));
    try std.testing.expectEqual(Credential.Rejection.key_rejected, keyed.rejection(null));
    try std.testing.expectEqual(Credential.Rejection.settle, Credential.rejection(.none, null));
    try signed_in.validate("http://127.0.0.1:9/responses", null);
    try std.testing.expectError(error.InvalidCodexFixtureEndpoint, signed_in.validate(managed_endpoint, null));
    try std.testing.expectError(error.InsecureKeyEndpoint, keyed.validate("http://127.0.0.1:9/responses", null));
    try Credential.validate(.none, "http://127.0.0.1:9/responses", null);
    var shared: provider_transport.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    var headers: Headers = .{};
    defer headers.deinit();
    try Credential.fields(.none, "http://127.0.0.1:9/responses", null, null, &shared, &headers);
    try std.testing.expectEqual(@as(usize, 0), headers.fields().len);
}

test "credential lease failure changes the routing owner only for definite sign-out" {
    try std.testing.expectEqual(Credential.routingOwner(.none, null), Credential.routingOwnerAfterLeaseFailure(error.SignedOut).?);
    for ([_]anyerror{ error.FileNotFound, error.AccessDenied, error.InvalidRecord, error.RefreshRequestNotSent, error.RefreshRequiresLogin, error.RefreshTokenExpired }) |err| {
        try std.testing.expect(Credential.routingOwnerAfterLeaseFailure(err) == null);
    }
}

test "a Host's served set names each provider it serves and its credential" {
    var providers: Providers = .{};
    try std.testing.expect(!providers.any());
    try std.testing.expectEqual(protocol.Route.unserved, providers.served().route("codex"));
    providers.table.set(provider_route.nameOf(.codex), .{ .formats = .testingResponses("http://127.0.0.1:1/responses"), .credential = .none }) catch unreachable;
    try std.testing.expect(providers.any() and providers.serves(provider_route.nameOf(.codex)));
    try std.testing.expectEqual(protocol.Route.endpoint, providers.served().route("codex"));
    try std.testing.expectEqual(providers.get(provider_route.nameOf(.codex)).?, try providers.serving(provider_route.nameOf(.codex), .@"openai-responses/1"));
    try std.testing.expectError(error.SessionDamaged, providers.serving(provider_route.nameOf(.openai), .@"openai-responses/1"));
    try std.testing.expect(!providers.anySignIn());
    providers.table.set(provider_route.nameOf(.codex), .{ .formats = .testingResponses(endpoint(.codex)), .credential = .{ .chatgpt_device = .{ .path = "/c" } } }) catch unreachable;
    try std.testing.expectEqual(protocol.Route.chatgpt_device, providers.served().route("codex"));
    try std.testing.expect(providers.anySignIn());
    try std.testing.expectEqualStrings("/c", providers.get(provider_route.nameOf(.codex)).?.credential.signIn().?.path);
    providers.table.set(provider_route.nameOf(.chatgpt), .{ .formats = .testingResponses(endpoint(.chatgpt)), .credential = .{ .chatgpt_plan = .{ .path = "/p" } } }) catch unreachable;
    try std.testing.expectEqual(protocol.Route.chatgpt_plan, providers.served().route("chatgpt"));
    try std.testing.expectEqual(protocol.Route.unserved, providers.served().route("openai"));
    try std.testing.expectEqual(Authentication{ .path = "/c", .wire = .codex_device }, providers.get(provider_route.nameOf(.codex)).?.credential.signIn().?);
    try std.testing.expectEqual(Authentication{ .path = "/p", .wire = .chatgpt_plan }, providers.get(provider_route.nameOf(.chatgpt)).?.credential.signIn().?);
    try std.testing.expect(!acceptsOutputSchema(.chatgpt_device) and acceptsOutputSchema(.chatgpt_plan));
}

test "USG-6 a device-code sign-in sends its credential to ChatGPT's responses and usage URLs only" {
    var lease: Lease = undefined;
    lease.record = try testRecord("device-account", false, "device-access", 4);
    var credentials: provider_transport.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const device: Credential = .{ .chatgpt_device = .{ .path = "/c" } };
    for ([_][]const u8{ managed_endpoint, managed_usage_endpoint }) |target| {
        var headers: Headers = .{};
        defer headers.deinit();
        try device.fields(target, null, &lease, &credentials, &headers);
        try std.testing.expectEqualStrings("Bearer device-access", headers.fields()[0].value);
        try std.testing.expectEqualStrings("device-account", headers.fields()[1].value);
    }
    var refused: Headers = .{};
    try std.testing.expectError(error.ManagedEndpointMismatch, device.fields(api_endpoint, null, &lease, &credentials, &refused));
    try std.testing.expectEqual(@as(?*provider_transport.SharedCredential, null), credentials.head);
}

test "a ChatGPT plan sign-in sends a bearer and user-agent, only to OpenAI's API" {
    var lease: Lease = undefined;
    lease.record = try testRecord("plan-subject", false, "plan-access", 4);
    var credentials: provider_transport.Credentials = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    const plan: Credential = .{ .chatgpt_plan = .{ .path = "/p" } };
    try std.testing.expect(plan.leased());
    {
        var headers: Headers = .{};
        defer headers.deinit();
        try plan.fields(api_endpoint, null, &lease, &credentials, &headers);
        const entries = headers.fields();
        try std.testing.expectEqual(@as(usize, 2), entries.len);
        try std.testing.expectEqualStrings("authorization", entries[0].name);
        try std.testing.expectEqualStrings("Bearer plan-access", entries[0].value);
        try std.testing.expect(entries[0].sensitive);
        try std.testing.expectEqualStrings("user-agent", entries[1].name);
        for (entries) |entry| try std.testing.expect(provider_transport.hostField(entry.name));
    }
    {
        var headers: Headers = .{};
        defer headers.deinit();
        try plan.fields(api_models_endpoint, null, &lease, &credentials, &headers);
        try std.testing.expectEqualStrings("Bearer plan-access", headers.fields()[0].value);
    }
    var refused: Headers = .{};
    try std.testing.expectError(error.ManagedEndpointMismatch, plan.fields(managed_endpoint, null, &lease, &credentials, &refused));
    const fixture: Credential = .{ .chatgpt_plan = .{ .path = "/p", .refresh = .{ .fixture_endpoint = "http://127.0.0.1:9/token" } } };
    try std.testing.expectError(error.InvalidManagedFixture, fixture.fields("http://127.0.0.1:9/responses", null, &lease, &credentials, &refused));
    try lease.record.client_id.set(credential_policy.fixture_client_id);
    {
        var headers: Headers = .{};
        defer headers.deinit();
        try fixture.fields("http://127.0.0.1:9/responses", null, &lease, &credentials, &headers);
        try std.testing.expectEqual(@as(usize, 2), headers.fields().len);
    }
    try fixture.validate("http://127.0.0.1:9/responses", null);
    try std.testing.expectError(error.InvalidCodexFixtureEndpoint, fixture.validate(api_endpoint, null));
    const remote_token: Credential = .{ .chatgpt_plan = .{ .path = "/p", .refresh = .{ .fixture_endpoint = "https://auth.example/token" } } };
    try std.testing.expectError(error.InvalidCodexFixtureEndpoint, remote_token.validate("http://127.0.0.1:9/responses", null));
    try std.testing.expectEqual(Credential.Rejection{ .refresh_once = .{ .source = .{ .path = "/p", .wire = .chatgpt_plan }, .generation = 4 } }, plan.rejection(&lease));
    try std.testing.expectEqual(@as(?*provider_transport.SharedCredential, null), credentials.head);
}

test "a sign-in's routing owner is its account and FedRAMP binding, which a refresh keeps" {
    const signed_in: Credential = .{ .chatgpt_device = .{ .path = "/c" } };
    var owners: [4]turn_states.TurnStates.Owner = undefined;
    for ([_][]const u8{ "acct", "acct", "other", "acct" }, [_]bool{ false, false, false, true }, [_][]const u8{ "token-1", "token-2", "token-1", "token-1" }, &owners) |account, fedramp, access, *owner| {
        var lease: Lease = undefined;
        lease.record = .{ .generation = 1, .account_id = .{}, .fedramp = fedramp, .id_token = .{}, .access_token = .{}, .refresh_token = .{}, .expires_at = 0, .refreshed_at = 0 };
        try lease.record.account_id.set(account);
        try lease.record.access_token.set(access);
        owner.* = signed_in.routingOwner(&lease);
    }
    try std.testing.expectEqualSlices(u8, &owners[0], &owners[1]);
    try std.testing.expect(!std.mem.eql(u8, &owners[0], &owners[2]));
    try std.testing.expect(!std.mem.eql(u8, &owners[0], &owners[3]));
    const keyed: Credential = .{ .key_file = .{ .key = "sk-test" } };
    try std.testing.expectEqualSlices(u8, &keyed.routingOwner(null), &Credential.routingOwner(.none, null));
}

test "the model list sits beside the Responses endpoint" {
    try std.testing.expectEqualStrings("https://api.openai.com/v1", responsesBase(endpoint(.openai)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), responsesBase("https://host/v1/chat"));
}

test "only an official legacy API endpoint provides catalog and price defaults" {
    const settings = try std.testing.allocator.create(@import("host_settings.zig").Settings);
    defer std.testing.allocator.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    settings.providers.entries.codex.?.unauthenticated.value = true;
    settings.providers.entries.chatgpt = null;
    const legacy = &settings.providers.entries.openai.?;
    legacy.key.bytes.len = 3;
    @memcpy(legacy.key.bytes.bytes[0..3], "key");
    legacy.endpoint = .{};
    for ([_][]const u8{ provider_name.api_endpoint, "https://api.openai.com:443/v1/responses", "https://gateway.example/responses", "https://api.openai.com.example/v1/responses" }, 0..) |target, index| {
        try legacy.endpoint.?.text.set(target);
        const sources = fromSettings(settings, &no_connected);
        const routes = sources.served();
        try std.testing.expectEqual(index < 2, routes.binding("openai").provider != null);
        try std.testing.expectEqual(index < 2, routes.binding("openai").imageCostRule("gpt-4.1") != null);
        try std.testing.expectEqualStrings(target, sources.get(provider_route.nameOf(.openai)).?.formats.only().url);
        try std.testing.expect(sources.liveList(provider_route.nameOf(.openai)) != null);
        try std.testing.expectEqualStrings("openai", routes.binding("codex").provider.?);
    }
}

test "prepared provider projection derives every credential endpoint and Host trust" {
    const hs = @import("host_settings.zig");
    const gpa = std.testing.allocator;
    const settings = try gpa.create(hs.Settings);
    defer gpa.destroy(settings);
    settings.* = .{};
    defer settings.deinit();
    settings.network.ca_file = .{};
    try settings.network.ca_file.?.text.set("relative/root.pem");
    inline for (std.enums.values(Provider)) |named| {
        const entry = &@field(settings.providers.entries, @tagName(named)).?;
        switch (comptime named.facts().credential) {
            .api_key => {
                entry.key.bytes.len = 3;
                @memcpy(entry.key.bytes.bytes[0..3], "key");
                entry.endpoint = .{};
                try entry.endpoint.?.text.set("https://proxy.example/responses");
            },
            .sign_in => {
                entry.credential_file = .{};
                try entry.credential_file.?.text.set("/tmp/" ++ @tagName(named) ++ ".json");
            },
        }
    }
    const served = fromSettings(settings, &no_connected);
    try std.testing.expectEqualStrings("relative/root.pem", served.ca_file.?);
    inline for (std.enums.values(Provider)) |named| {
        const entry = served.get(provider_route.nameOf(named)).?;
        try std.testing.expectEqual(named.facts().codec, entry.formats.only().codec);
        try std.testing.expectEqual(named.runsTool("web_search"), entry.formats.only().web_search);
        try std.testing.expectEqualStrings(if (comptime named.facts().credential == .api_key) "https://proxy.example/responses" else endpoint(named), entry.formats.only().url);
        switch (comptime named.facts().credential) {
            .api_key => try std.testing.expectEqualStrings("key", entry.credential.key_file.key),
            .sign_in => try std.testing.expectEqualStrings("/tmp/" ++ @tagName(named) ++ ".json", entry.credential.signIn().?.path),
        }
        @field(settings.providers.entries, @tagName(named)).?.unauthenticated.value = true;
    }
    const uncredentialed = fromSettings(settings, &no_connected);
    inline for (std.enums.values(Provider)) |named| try std.testing.expect(uncredentialed.get(provider_route.nameOf(named)).?.credential == .none);
    inline for (std.enums.values(Provider)) |named| {
        const entry = &@field(settings.providers.entries, @tagName(named)).?;
        entry.unauthenticated.value = false;
        entry.endpoint = .{};
        try entry.endpoint.?.text.set("http://127.0.0.1:9/responses");
    }
    settings.providers.entries.chatgpt.?.token_endpoint = .{};
    try settings.providers.entries.chatgpt.?.token_endpoint.?.text.set("http://127.0.0.1:9/oauth/token");
    const fixture = fromSettings(settings, &no_connected);
    try std.testing.expect(fixture.get(provider_route.nameOf(.openai)).?.credential.key_file.fixture);
    try std.testing.expect(fixture.get(provider_route.nameOf(.codex)).?.credential.chatgpt_device.refresh == .synthetic);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/oauth/token", fixture.get(provider_route.nameOf(.chatgpt)).?.credential.chatgpt_plan.refresh.fixture_endpoint);
    inline for (std.enums.values(Provider)) |named| {
        @field(settings.providers.entries, @tagName(named)).?.unauthenticated.value = true;
    }
    const unauthenticated_fixture = fromSettings(settings, &no_connected);
    inline for (std.enums.values(Provider)) |named| try std.testing.expect(unauthenticated_fixture.get(provider_route.nameOf(named)).?.credential == .none);
    settings.providers.entries.openai = null;
    try std.testing.expect(!fromSettings(settings, &no_connected).serves(provider_route.nameOf(.openai)));
}

test "each route says how its model list reads, and a provider's list is live only over one that has a list" {
    const plan: Credential = .{ .chatgpt_plan = .{ .path = "/p" } };
    const keyed: Credential = .{ .key_file = .{ .key = "sk-test" } };
    const device: Credential = .{ .chatgpt_device = .{ .path = "/c" } };
    try std.testing.expectEqual(@as(?Listing, .chatgpt_plan), plan.listing());
    try std.testing.expectEqual(@as(?Listing, .openai), keyed.listing());
    try std.testing.expectEqual(@as(?Listing, null), device.listing());
    try std.testing.expectEqual(@as(?Listing, null), Credential.listing(.none));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: model_list.IdBuffer = undefined;
    const plan_body = "{\"models\":[{\"slug\":\"gpt-6-sol\",\"visibility\":\"list\"},{\"slug\":\"hidden\",\"visibility\":\"hide\"}]}";
    const key_body = "{\"data\":[{\"id\":\"gpt-6-luna\"}]}";
    try std.testing.expectEqualStrings("gpt-6-sol\n", (try Listing.chatgpt_plan.parse(arena.allocator(), plan_body, &out)).bytes);
    try std.testing.expectError(error.InvalidModelList, Listing.chatgpt_plan.parse(arena.allocator(), key_body, &out));
    try std.testing.expectEqualStrings("gpt-6-luna\n", (try Listing.openai.parse(arena.allocator(), key_body, &out)).bytes);
    try std.testing.expectError(error.InvalidModelList, Listing.openai.parse(arena.allocator(), plan_body, &out));

    var providers: Providers = .{};
    for (std.enums.values(Provider)) |name| try std.testing.expect(providers.liveList(provider_route.nameOf(name)) == null);
    try std.testing.expectEqual(@as(usize, 0), providers.liveLists());
    providers.table.set(provider_route.nameOf(.codex), .{ .formats = .testingResponses(endpoint(.codex)), .credential = device }) catch unreachable;
    providers.table.set(provider_route.nameOf(.openai), .{ .formats = .testingResponses(endpoint(.openai)), .credential = keyed, .list = .openai }) catch unreachable;
    providers.table.set(provider_route.nameOf(.chatgpt), .{ .formats = .testingResponses(endpoint(.chatgpt)), .credential = plan, .list = .chatgpt_plan }) catch unreachable;
    try std.testing.expect(providers.liveList(provider_route.nameOf(.codex)) == null);
    try std.testing.expectEqual(providers.get(provider_route.nameOf(.openai)).?, providers.liveList(provider_route.nameOf(.openai)).?);
    try std.testing.expectEqual(providers.get(provider_route.nameOf(.chatgpt)).?, providers.liveList(provider_route.nameOf(.chatgpt)).?);
    try std.testing.expectEqual(@as(usize, 2), providers.liveLists());
    providers.table.set(provider_route.nameOf(.openai), .{ .formats = .testingResponses("http://127.0.0.1:9/responses"), .credential = .none, .list = null }) catch unreachable;
    providers.table.set(provider_route.nameOf(.chatgpt), .{ .formats = .testingResponses("http://127.0.0.1:9/chat"), .credential = plan, .list = .chatgpt_plan }) catch unreachable;
    try std.testing.expect(providers.liveList(provider_route.nameOf(.openai)) == null and providers.liveList(provider_route.nameOf(.chatgpt)) == null);
    providers.table.set(provider_route.nameOf(.codex), .{ .formats = .testingResponses("http://127.0.0.1:9/responses"), .credential = keyed, .list = null }) catch unreachable;
    try std.testing.expect(providers.liveList(provider_route.nameOf(.codex)) == null);
    try std.testing.expectEqual(@as(usize, 0), providers.liveLists());
    providers.table.set(provider_route.nameOf(.openai), .{ .formats = .testingResponses("http://127.0.0.1:9/responses"), .credential = .none, .list = .openai }) catch unreachable;
    try std.testing.expectEqual(providers.get(provider_route.nameOf(.openai)).?, providers.liveList(provider_route.nameOf(.openai)).?);
    try std.testing.expectEqual(@as(usize, 1), providers.liveLists());
    providers.table.set(provider_route.nameOf(.openai), .{ .formats = .testingResponses("http://127.0.0.1:9/responses"), .credential = .none, .list = null }) catch unreachable;
    try std.testing.expectEqual(@as(usize, 0), providers.liveLists());

    const alpha = connection.Name.parse("alpha").?;
    const beta = connection.Name.parse("beta").?;
    providers.table.set(alpha, .{ .formats = .testingResponses("https://alpha.example/v1/responses"), .credential = keyed, .list = .openai }) catch unreachable;
    providers.table.set(beta, .{ .formats = .testingResponses("https://beta.example/v1/responses"), .credential = keyed }) catch unreachable;
    try std.testing.expectEqual(providers.get(alpha).?, providers.liveList(alpha).?);
    try std.testing.expect(providers.liveList(beta) == null);
    try std.testing.expectEqual(@as(usize, 1), providers.liveLists());
    try std.testing.expectEqual(@as(?ListingSlot, .ofConnection(3)), providers.listingSlot(alpha));
    try std.testing.expectEqual(@as(?ListingSlot, null), providers.listingSlot(connection.Name.parse("gamma").?));
}

test "Draft and saved discovery use the connection base and only legacy endpoints require the format suffix" {
    const allocator = std.testing.allocator;
    const name = connection.Name.parse("gateway").?;
    const policy: connection.Connection = .{
        .name = name,
        .label = "Gateway",
        .base_url = "https://gateway.example/v1/",
        .credential = .none,
        .headers = &.{},
        .refusals = &.{},
        .formats = &.{},
        .assign = &.{},
        .models = .{ .list = .openai, .allow = null },
    };
    for ([_]struct { endpoint: []const u8, codec: provider_name.Codec, listing: ?Listing, url: ?[]const u8 }{
        .{ .endpoint = "https://gateway.example/v1/responses", .codec = .@"openai-responses/2", .listing = .openai, .url = "https://gateway.example/v1/models" },
        .{ .endpoint = "https://gateway.example/custom", .codec = .@"openai-responses/2", .listing = .openai, .url = null },
        .{ .endpoint = "https://gateway.example/v1/messages", .codec = .@"anthropic-messages/1", .listing = .openai, .url = "https://gateway.example/v1/models" },
        .{ .endpoint = "https://gateway.example/v1/messages", .codec = .@"anthropic-messages/1", .listing = .anthropic, .url = "https://gateway.example/v1/models?limit=1000" },
        .{ .endpoint = "https://gateway.example/v1/responses", .codec = .@"anthropic-messages/1", .listing = .openai, .url = null },
        .{ .endpoint = "https://gateway.example/v1/responses", .codec = .@"openai-responses/2", .listing = null, .url = null },
    }) |row| {
        var draft: Served = .{ .formats = .one(.{ .url = row.endpoint, .codec = row.codec }), .credential = .none, .list = row.listing };
        var saved: Providers = .{};
        try saved.table.set(name, draft);
        const from_draft = draft.modelDiscovery();
        const from_saved = if (saved.liveList(name)) |served| served.modelDiscovery() else null;
        try std.testing.expectEqual(from_draft, from_saved);
        if (row.url) |expected| {
            const actual = try (from_draft orelse return error.TestUnexpectedResult).url(allocator);
            defer allocator.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        } else try std.testing.expect(from_draft == null);
        draft.policy = &policy;
        try saved.table.set(name, draft);
        const configured = draft.modelDiscovery();
        try std.testing.expectEqual(configured, if (saved.liveList(name)) |served| served.modelDiscovery() else null);
        if (row.listing) |listing| {
            const actual = try configured.?.url(allocator);
            defer allocator.free(actual);
            try std.testing.expectEqualStrings(if (listing == .anthropic) "https://gateway.example/v1/models?limit=1000" else "https://gateway.example/v1/models", actual);
        } else try std.testing.expect(configured == null);
    }
}

test "fromSettings serves each key connection at its own URL with its own key, and nothing for an absent name" {
    var settings: @import("host_settings.zig").Settings = .{};
    inline for (std.enums.values(Provider)) |named| @field(settings.providers.entries, @tagName(named)) = null;
    var connected: Connected = .{ .allocator = std.testing.allocator };
    const presentation: Connected.Presentation = .{ .label = "Alpha", .formats = .testingResponses("https://alpha.example/v1/responses"), .list = .openai };
    try connected.add(connection.Name.parse("alpha").?, presentation, .{ .key = "sk-alpha-key" }, false);
    try connected.add(connection.Name.parse("beta").?, .{ .label = "Beta", .formats = .testingResponses("https://beta.example/v1/responses") }, .{ .key = "sk-beta-key" }, false);
    defer connected.wipe();
    const served = fromSettings(&settings, &connected);
    try std.testing.expect(served.any() and served.serves(connection.Name.parse("alpha").?));
    const alpha = served.get(connection.Name.parse("alpha").?).?;
    try std.testing.expectEqualStrings("https://alpha.example/v1/responses", alpha.formats.only().url);
    try std.testing.expectEqualStrings("sk-alpha-key", alpha.credential.key_file.key);
    try std.testing.expectEqualStrings("https://beta.example/v1/responses", served.get(connection.Name.parse("beta").?).?.formats.only().url);
    try std.testing.expectEqualStrings("sk-beta-key", served.get(connection.Name.parse("beta").?).?.credential.key_file.key);
    try std.testing.expect(served.get(connection.Name.parse("gamma").?) == null);
    try std.testing.expectEqual(protocol.Route.key_file, served.served().route("alpha"));
    try std.testing.expect(alpha.list == .openai and served.get(connection.Name.parse("beta").?).?.list == null);
    try std.testing.expectEqual(@as(usize, 1), served.liveLists());
}

test "a keyless connected entry yields the none credential, which sends no header, and lists by its presentation's format" {
    var settings: @import("host_settings.zig").Settings = .{};
    inline for (std.enums.values(Provider)) |named| @field(settings.providers.entries, @tagName(named)) = null;
    var connected: Connected = .{ .allocator = std.testing.allocator };
    defer connected.wipe();
    try connected.add(connection.Name.parse("gateway").?, .{ .label = "Gateway", .formats = .testingResponses("http://localhost:42069/v1/responses"), .list = .openai }, .none, false);
    const served = fromSettings(&settings, &connected);
    const gateway = served.get(connection.Name.parse("gateway").?).?;
    try std.testing.expectEqual(@as(std.meta.Tag(Credential), .none), std.meta.activeTag(gateway.credential));
    try std.testing.expectEqualStrings("http://localhost:42069/v1/responses", gateway.formats.only().url);
    try std.testing.expectEqual(protocol.Route.endpoint, served.served().route("gateway"));
    try std.testing.expectEqual(gateway, served.liveList(connection.Name.parse("gateway").?).?);
    try std.testing.expectEqual(@as(usize, 1), served.liveLists());
}

test "a built-in route lists by its credential only when the credential is authenticated" {
    var settings: @import("host_settings.zig").Settings = .{};
    inline for (std.enums.values(Provider)) |named| if (named != .openai) {
        @field(settings.providers.entries, @tagName(named)) = null;
    };
    settings.providers.entries.openai.?.unauthenticated.value = true;
    try std.testing.expectEqual(@as(?Listing, null), fromSettings(&settings, &no_connected).get(provider_route.nameOf(.openai)).?.list);
    settings.providers.entries.openai.?.unauthenticated.value = false;
    try std.testing.expectEqual(@as(?Listing, .openai), fromSettings(&settings, &no_connected).get(provider_route.nameOf(.openai)).?.list);
}

test "two named sign-ins serve their own records and routes, apart from a key connection" {
    var settings: @import("host_settings.zig").Settings = .{};
    inline for (std.enums.values(Provider)) |named| @field(settings.providers.entries, @tagName(named)) = null;
    var connected: Connected = .{ .allocator = std.testing.allocator };
    defer connected.wipe();
    const presentation: Connected.Presentation = .{ .label = "Work", .formats = .one(.{ .url = "https://chatgpt.example/backend-api/codex/responses", .codec = .@"openai-responses/3", .web_search = true }), .list = .chatgpt_plan };
    try connected.add(connection.Name.parse("work").?, presentation, .{ .sign_in = .{ .kind = .plan, .path = "/records/work.json" } }, false);
    try connected.add(connection.Name.parse("personal").?, presentation, .{ .sign_in = .{ .kind = .plan, .path = "/records/personal.json" } }, false);
    try connected.add(connection.Name.parse("device").?, .{ .label = "Device", .formats = .testingResponses("https://chatgpt.example/backend-api/codex/responses") }, .{ .sign_in = .{ .kind = .device, .path = "/records/device.json" } }, true);
    try connected.add(connection.Name.parse("alpha").?, .{ .label = "Alpha", .formats = .testingResponses("https://alpha.example/v1/responses") }, .{ .key = "sk-alpha-key" }, false);
    const served = fromSettings(&settings, &connected);
    const table = served.served();
    try std.testing.expectEqual(protocol.Route.chatgpt_plan, table.route("work"));
    try std.testing.expectEqual(protocol.Route.chatgpt_plan, table.route("personal"));
    try std.testing.expectEqual(protocol.Route.chatgpt_device, table.route("device"));
    try std.testing.expectEqual(protocol.Route.key_file, table.route("alpha"));
    try std.testing.expectEqualStrings("/records/work.json", served.get(connection.Name.parse("work").?).?.credential.signIn().?.path);
    try std.testing.expectEqualStrings("/records/personal.json", served.get(connection.Name.parse("personal").?).?.credential.signIn().?.path);
    try std.testing.expectEqual(Authentication.RefreshTarget.synthetic, served.get(connection.Name.parse("device").?).?.credential.signIn().?.refresh);
}

test "a connection keeps its own facts under a built-in name, and a built-in entry carries the built-in facts" {
    var settings: @import("host_settings.zig").Settings = .{};
    inline for (std.enums.values(Provider)) |named| @field(settings.providers.entries, @tagName(named)) = null;
    settings.providers.entries.codex = .{ .credential_file = .{} };
    var connected: Connected = .{ .allocator = std.testing.allocator };
    defer connected.wipe();
    try connected.add(connection.Name.parse("openai").?, .{ .label = "Alpha", .formats = .one(.{ .url = "https://alpha.example/v1/responses", .codec = .@"openai-responses/3", .web_search = false }) }, .{ .key = "sk-alpha-key" }, false);
    try connected.add(connection.Name.parse("beta").?, .{ .label = "Beta", .formats = .one(.{ .url = "https://beta.example/v1/responses", .codec = .@"openai-responses/1", .web_search = true }) }, .{ .key = "sk-beta-key" }, false);
    const served = fromSettings(&settings, &connected).served();
    for ([_]struct { name: []const u8, codec: connection.Codec, search: bool }{
        .{ .name = "openai", .codec = .@"openai-responses/3", .search = false },
        .{ .name = "beta", .codec = .@"openai-responses/1", .search = true },
        .{ .name = "codex", .codec = Provider.codex.facts().codec, .search = Provider.codex.runsTool("web_search") },
    }) |case| {
        const codec = served.protocols(case.name).creation("model", null).?;
        try std.testing.expectEqual(case.codec, codec);
        try std.testing.expectEqual(case.search, served.binding(case.name).runsTool(codec, "web_search"));
    }
}

test "the served set holds the longest connections list beside every built-in, and an openai connection replaces its built-in" {
    var settings: @import("host_settings.zig").Settings = .{};
    settings.providers.entries.codex = .{};
    settings.providers.entries.chatgpt = .{};
    settings.providers.entries.openai = .{};
    inline for (.{ false, true }) |replace_openai| {
        var connected: Connected = .{ .allocator = std.testing.allocator };
        defer connected.wipe();
        var names: [connection.max_list][4]u8 = undefined;
        for (0..connection.max_list) |index| {
            const name = if (replace_openai and index == 0) "openai" else std.fmt.bufPrint(&names[index], "c{d}", .{index}) catch unreachable;
            try connected.add(connection.Name.parse(name).?, .{ .label = "Alpha", .formats = .testingResponses("https://alpha.example/v1/responses") }, .{ .key = "sk-alpha-key" }, false);
        }
        settings.providers.entries.codex.?.credential_file = .{};
        settings.providers.entries.chatgpt.?.credential_file = .{};
        const served = fromSettings(&settings, &connected).served();
        try std.testing.expectEqual(@as(usize, connection.max_list + 3) - @intFromBool(replace_openai), served.items().len);
        try std.testing.expectEqual(protocol.Route.key_file, served.route("openai"));
    }
}

test "each saved codec sends the connection credential to its family path and refuses an absent family" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const peer = try http.testing.Peer.start(allocator, .{});
    defer peer.stop();
    const name = connection.Name.parse("gateway").?;
    const base = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1/", .{peer.port});
    defer allocator.free(base);
    const cases = std.EnumArray(connection.Family, struct { codec: connection.Codec, path: []const u8, missing: []const u8 }).init(.{
        .responses = .{ .codec = .@"openai-responses/3", .path = "/v1/responses", .missing = "no-responses" },
        .messages = .{ .codec = .@"anthropic-messages/1", .path = "/v1/custom/messages", .missing = "no-messages" },
        .chat_completions = .{ .codec = .@"openai-chat-completions/1", .path = "/v1/chat/completions", .missing = "no-chat" },
    });
    const families = std.enums.values(connection.Family);
    var formats: provider_transport.Formats = .{};
    var urls: [families.len][256]u8 = undefined;
    for (families, &urls) |family, *buffer| {
        const policy: connection.Connection = .{
            .name = name,
            .label = "Gateway",
            .base_url = base,
            .credential = .none,
            .headers = &.{},
            .refusals = &.{},
            .assign = &.{},
            .models = .{ .list = .openai, .allow = null },
            .formats = &.{.{ .family = family, .dialect = cases.get(family).codec, .web_search = family == .responses, .path = if (family == .messages) "/custom/messages" else null }},
        };
        formats.put(try connection.resolveEndpoint(&policy, policy.only().?, buffer));
    }
    var connected: Connected = .{ .allocator = allocator };
    defer connected.wipe();
    try connected.add(name, .{ .label = "Gateway", .formats = formats }, .{ .key = "sk-shared" }, true);
    const served = connected.entries[0].served(null);
    try served.validate(null);
    var endpoints: provider_transport.Endpoints = .{};
    try endpoints.set(name, served.formats);
    for (families) |family| {
        var subset = served.formats;
        subset.by_family.remove(family);
        try endpoints.set(connection.Name.parse(cases.get(family).missing).?, subset);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var used: std.atomic.Value(u64) = .init(0);
    var credentials: provider_transport.Credentials = .{ .allocator = allocator, .io = io };
    defer credentials.deinit();
    var reactor: provider_transport.Reactor = undefined;
    try reactor.initForTesting(allocator, io, .{
        .endpoints = endpoints,
        .credentials = &credentials,
        .capacity = 1,
        .inactivity_seconds = 5,
        .scratch_path = root[0..try tmp.dir.realPath(io, &root)],
        .budget = .{ .used = &used, .limit = 4096 },
    });
    defer reactor.deinit();
    for (std.enums.values(connection.Codec), 0..) |codec, index| {
        const family = connection.codecFamily(codec);
        const missing = connection.Name.parse(cases.get(family).missing).?;
        try std.testing.expectEqual(family == .responses, served.formats.by_family.get(family).?.web_search);
        var headers: Headers = .{};
        defer headers.deinit();
        var subset = served;
        subset.formats = endpoints.get(missing).?;
        try std.testing.expectError(error.IncompatibleConnection, subset.requestHeaders(codec, null, null, &credentials, &headers));
        try std.testing.expectError(error.IncompatibleConnection, reactor.requestEndpoint(missing, codec));
        try served.requestHeaders(codec, null, null, &credentials, &headers);
        const file = try tmp.dir.createFile(io, "request", .{ .read = true });
        var owned = true;
        defer if (owned) file.close(io);
        try file.writeStreamingAll(io, "{}");
        try std.testing.expect(reactor.budget.charge(2));
        const request: provider_transport.PreparedRequest = .{
            .file = file,
            .length = 2,
            .charged = 2,
            .structured_output = false,
            .provider = name,
            .codec = codec,
            .headers = .{ .count = 0 },
        };
        var transfer: provider_transport.Transfer = undefined;
        var retained: ?@import("named_scratch.zig").Owner = null;
        try transfer.start(&reactor, &request, .{ .session = "abcdef".*, .turn_id = 1, .operation_id = @intCast(index + 1), .attempt_ordinal = 1 }, .{
            .fields = headers.fields(),
            .credential = headers.takeCredential(),
        }, &retained);
        owned = false;
        defer transfer.deinit();
        reactor.launch(&transfer);
        const poll = @import("test_poll");
        try poll.waitUntil(io, poll.after(io, .fromSeconds(5)), .{ .peer = peer, .reactor = &reactor }, struct {
            fn finished(context: anytype) !bool {
                try context.reactor.client.drive(context.reactor);
                try context.peer.pump();
                return context.reactor.finishedCount() != 0;
            }
        }.finished);
        try std.testing.expectEqual(index + 1, peer.streams.items.len);
        const sent = peer.streams.items[index];
        try std.testing.expectEqualStrings(cases.get(family).path, sent.path.items);
        try std.testing.expectEqualStrings("Bearer sk-shared", sent.authorization.items);
    }
}
