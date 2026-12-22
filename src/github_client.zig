const std = @import("std");
const transport = @import("github_transport.zig");
const Repository = @import("github_rest_link.zig").Repository;
const Cache = @import("github_rest_cache.zig");
const Reply = @import("github_reply.zig").Reply;
const Allocator = std.mem.Allocator;
const Response = transport.Response;
const test_hooks = @import("builtin").is_test or @import("build_options").test_pauses;

const Api = enum { rest, graphql };
pub const Budget = enum { rest, graphql, both };

pub const Limits = struct {
    rest: i64 = 0,
    graphql: i64 = 0,

    pub fn blockedUntil(self: Limits, budget: Budget, now: i64) ?i64 {
        const deadline = switch (budget) {
            .rest => self.rest,
            .graphql => self.graphql,
            .both => @max(self.rest, self.graphql),
        };
        return if (deadline > now) deadline else null;
    }

    fn observe(self: *Limits, api: Api, reply: Reply, now: i64) void {
        if (reply.limit() == .secondary) {
            const shared = reply.retryAfter(now) orelse now +| 60;
            self.rest = @max(self.rest, shared);
            self.graphql = @max(self.graphql, shared);
        }
        if (reply.pauseUntil(now)) |deadline| switch (api) {
            .rest => self.rest = @max(self.rest, deadline),
            .graphql => self.graphql = @max(self.graphql, deadline),
        };
    }
};

pub const Client = struct {
    io: std.Io,
    login: []const u8,
    secret: *const transport.Secret,
    deadline: transport.Deadline,
    cancel: transport.Cancel,
    origin: if (test_hooks) ?[]const u8 else void,
    cache: *Cache,
    memory: Allocator,
    limits: *Limits,
    revoked: bool = false,
    poll_time: i64 = 0,
    last_request: Budget = .rest,
    verified: ?Repository = null,

    fn currentTime(self: *Client) i64 {
        return @max(self.poll_time, @as(i64, @intCast(std.Io.Clock.real.now(self.io).toSeconds())));
    }

    pub fn endPoll(self: *Client) void {
        self.verified = null;
        if (self.revoked) self.cache.clear() else self.cache.endPoll();
    }

    fn check(self: *Client, budget: Budget) !void {
        if (self.revoked) return error.AuthenticationFailed;
        self.last_request = budget;
        if (self.limits.blockedUntil(budget, self.currentTime()) != null) return error.RateLimited;
    }

    pub fn retryAt(self: *const Client, budget: Budget, err: anyerror, now: i64) ?i64 {
        return self.limits.blockedUntil(if (err == error.RateLimited) self.last_request else budget, now);
    }

    pub fn get(self: *Client, arena: Allocator, endpoint: transport.Endpoint) !Response {
        return self.read(arena, endpoint, .shared);
    }

    pub fn getFresh(self: *Client, arena: Allocator, endpoint: transport.Endpoint) !Response {
        return self.read(arena, endpoint, .fresh);
    }

    pub fn repository(self: *Client, _: Allocator, base: []const u8) !Repository {
        if (self.verified) |repo| return repo;
        var reply = try self.fetch(self.memory, .{ .resource = base }, .shared);
        defer reply.deinit(self.memory);
        const repo = try @import("github_pages.zig").Repository.verify(self.memory, base, reply);
        if (self.cache.repository_id) |id| if (repo.id != id) return error.InvalidResponse;
        self.cache.repository_id = repo.id;
        self.verified = repo;
        return repo;
    }

    fn read(self: *Client, arena: Allocator, endpoint: transport.Endpoint, mode: Cache.Read) !Response {
        var reply = try self.fetch(arena, endpoint, mode);
        errdefer reply.deinit(arena);
        if (endpoint != .resource or reply.status != 200) return reply;
        if (self.cache.repository_id != null or reply.redirected_repo != null) {
            const base = Repository.prefix(endpoint.resource) orelse return error.InvalidResponse;
            const repo = try self.repository(arena, base);
            if (!repo.matches(reply.redirected_repo orelse base)) return error.InvalidResponse;
        }
        return reply;
    }

    fn fetch(self: *Client, arena: Allocator, endpoint: transport.Endpoint, mode: Cache.Read) !Response {
        if (self.revoked) return error.AuthenticationFailed;
        var buffer: transport.Endpoint.PathBuffer = undefined;
        const path = try endpoint.path(&buffer);
        self.cache.bind(if (test_hooks) self.origin orelse "" else "", self.login, self.secret.bytes);
        var fetch_state = switch (self.cache.request(path, mode)) {
            .reuse => |saved| return Cache.copy(arena, saved),
            .fetch => |pending| pending,
        };
        errdefer self.cache.forget(fetch_state.path);
        try self.check(.rest);
        var response = if (test_hooks and self.origin != null)
            try transport.getForTest(arena, self.io, self.secret, endpoint, &fetch_state, self.deadline, self.cancel, self.origin.?)
        else
            try transport.get(arena, self.io, self.secret, endpoint, &fetch_state, self.deadline, self.cancel);
        errdefer response.deinit(arena);
        try self.inspect(.rest, response);
        try self.cache.accept(arena, fetch_state.path, &response);
        return response;
    }

    pub fn graphql(self: *Client, arena: Allocator, request: transport.GraphqlRequest) !Response {
        try self.check(.graphql);
        var response = if (test_hooks and self.origin != null)
            try transport.readGraphqlForTest(arena, self.io, self.secret, request, self.deadline, self.cancel, self.origin.?)
        else
            try transport.readGraphql(arena, self.io, self.secret, request, self.deadline, self.cancel);
        errdefer response.deinit(arena);
        try self.inspect(.graphql, response);
        return response;
    }

    pub fn verify(self: *Client) !void {
        var response = try self.get(self.memory, .identity);
        defer response.deinit(self.memory);
        try response.reply().admit();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, self.memory, response.body, .{});
        if (!@import("github_observation.zig").sameLogin(parsed, self.login)) return error.AuthenticationFailed;
    }

    fn inspect(self: *Client, api: Api, response: Response) !void {
        if (response.status == 401) self.revoked = true;
        var reply = response.reply();
        reply.body_limit = try bodyLimit(self.memory, api, response);
        self.limits.observe(api, reply, self.currentTime());
        if (@import("github_observation.zig").reflects(self.secret.bytes, &.{ response.body, response.link, response.etag })) return error.InvalidResponse;
        if (api == .rest and reply.isRedirect()) return error.RateLimited;
        if (reply.body_limit != null) try reply.admit();
    }
};

fn bodyLimit(arena: Allocator, api: Api, response: Response) !?Reply.Limit {
    if (response.status != 403 and response.status != 429 and !(api == .graphql and response.status == 200)) return null;
    if (std.mem.indexOf(u8, response.body, "\"errors\"") == null and std.mem.indexOf(u8, response.body, "\"message\"") == null) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, arena, response.body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return null;
    if (secondaryMessage(root)) return .secondary;
    if (root.object.get("errors")) |errors| {
        if (errors == .array) for (errors.array.items) |item| {
            if (secondaryMessage(item)) return .secondary;
        };
    }
    if (api == .graphql and @import("github_observation.zig").graphqlRateLimited(root)) return .primary;
    return null;
}

fn secondaryMessage(value: std.json.Value) bool {
    if (value != .object) return false;
    const message = value.object.get("message") orelse return false;
    return message == .string and std.ascii.findIgnoreCase(message.string, "secondary rate limit") != null;
}

test "GitHub exhausted REST response blocks uncached followup requests" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const secret: transport.Secret = .{ .bytes = try arena.dupe(u8, "fixture") };
    var limits: Limits = .{};
    var cache = Cache.init(std.testing.allocator);
    defer cache.clear();
    var client: Client = .{
        .cache = &cache,
        .login = "a",
        .limits = &limits,
        .io = std.testing.io,
        .secret = &secret,
        .deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake),
        .cancel = &cancel,
        .memory = arena,
        .origin = "http://127.0.0.1:1",
    };
    try client.inspect(.rest, .{ .status = 200, .body = try arena.dupe(u8, "{}"), .rate_remaining = try arena.dupe(u8, "0") });
    const pull: transport.Endpoint = .{ .resource = "/repos/a/b/pulls/42" };
    try client.cache.store(pull.resource, .{ .status = 200, .body = try arena.dupe(u8, "old head") });
    const cached = try client.get(arena, pull);
    try std.testing.expectEqualStrings("old head", cached.body);
    try std.testing.expectError(error.RateLimited, client.getFresh(arena, pull));
    try std.testing.expectError(error.RateLimited, client.get(arena, pull));
    try std.testing.expectError(error.RateLimited, client.get(arena, .identity));
    try client.inspect(.rest, .{ .status = 429, .body = try arena.dupe(u8, "{}") });
    try std.testing.expectError(error.RateLimited, client.graphql(arena, .{ .merge_queue = .{ .owner = "org", .repo = "project", .number = 42 } }));
    try client.inspect(.graphql, .{ .status = 401, .body = try arena.dupe(u8, "{}") });
    try std.testing.expectError(error.AuthenticationFailed, client.get(arena, .identity));
    try std.testing.expectError(error.AuthenticationFailed, client.graphql(arena, .{ .merge_queue = .{ .owner = "org", .repo = "project", .number = 42 } }));
    client.endPoll();
}

test "GitHub budgets isolate primary limits and share secondary limits until reset" {
    const Case = struct {
        api: Api,
        reply: Reply,
        rest: ?i64 = null,
        graphql: ?i64 = null,
    };
    for ([_]Case{
        .{ .api = .graphql, .reply = .{ .status = 200, .rate_remaining = "0", .rate_reset = "1200" }, .graphql = 1200 },
        .{ .api = .rest, .reply = .{ .status = 403, .rate_remaining = "0", .rate_reset = "1100" }, .rest = 1100 },
        .{ .api = .rest, .reply = .{ .status = 429, .rate_remaining = "0", .rate_reset = "1100" }, .rest = 1100 },
        .{ .api = .rest, .reply = .{ .status = 429, .retry_after = "90", .rate_remaining = "0", .rate_reset = "1500" }, .rest = 1500, .graphql = 1090 },
        .{ .api = .rest, .reply = .{ .status = 429, .body_limit = .secondary, .rate_remaining = "0", .rate_reset = "1500" }, .rest = 1500, .graphql = 1060 },
        .{ .api = .graphql, .reply = .{ .status = 403, .body_limit = .secondary, .rate_remaining = "0", .rate_reset = "1500" }, .rest = 1060, .graphql = 1500 },
        .{ .api = .rest, .reply = .{ .status = 200, .rate_remaining = "0" }, .rest = 1060 },
        .{ .api = .graphql, .reply = .{ .status = 403 } },
        .{ .api = .rest, .reply = .{ .status = 429 }, .rest = 1060, .graphql = 1060 },
        .{ .api = .rest, .reply = .{ .status = 403, .retry_after = "30", .rate_remaining = "5", .rate_reset = "1600" }, .rest = 1030, .graphql = 1030 },
        .{ .api = .graphql, .reply = .{ .status = 403, .retry_after = "90" }, .rest = 1090, .graphql = 1090 },
        .{ .api = .graphql, .reply = .{ .status = 403, .retry_after = "90", .rate_remaining = "0", .rate_reset = "1500" }, .rest = 1090, .graphql = 1500 },
    }) |case| {
        var limits: Limits = .{};
        limits.observe(case.api, case.reply, 1000);
        for ([_]Budget{ .rest, .graphql }, [_]?i64{ case.rest, case.graphql }) |budget, expected| {
            try std.testing.expectEqual(expected, limits.blockedUntil(budget, 1000));
            if (expected) |deadline| {
                try std.testing.expectEqual(deadline, limits.blockedUntil(budget, deadline - 1));
                try std.testing.expectEqual(null, limits.blockedUntil(budget, deadline));
            }
        }
    }
}

test "GitHub service failures honor delay and date only on the affected API" {
    const now = 1_700_000_000;
    for ([_]Api{ .rest, .graphql }) |api| {
        for ([_][]const u8{ "120", "Tue, 14 Nov 2023 22:15:20 GMT" }) |header| {
            var limits: Limits = .{};
            limits.observe(api, .{ .status = 503, .retry_after = header, .rate_remaining = "2", .rate_reset = "1700000500" }, now);
            try std.testing.expectEqual(if (api == .rest) @as(?i64, now + 120) else null, limits.blockedUntil(.rest, now));
            try std.testing.expectEqual(if (api == .graphql) @as(?i64, now + 120) else null, limits.blockedUntil(.graphql, now));
        }
    }
}

test "GitHub budgets never shorten a longer primary or shared pause" {
    var limits: Limits = .{};
    limits.observe(.rest, .{ .status = 403, .rate_remaining = "0", .rate_reset = "1300" }, 1000);
    limits.observe(.graphql, .{ .status = 429, .retry_after = "90" }, 1010);
    try std.testing.expectEqual(1100, limits.blockedUntil(.graphql, 1010));
    try std.testing.expectEqual(1300, limits.blockedUntil(.rest, 1010));
    try std.testing.expectEqual(1300, limits.blockedUntil(.both, 1100));
    try std.testing.expectEqual(null, limits.blockedUntil(.both, 1300));
}

test "GitHub secondary limits come from error messages and never from watched content" {
    const message = "You have exceeded a secondary rate limit. Please wait a few minutes before you try again.";
    const Case = struct { api: Api, status: u16, body: []const u8, limited: bool };
    for ([_]Case{
        .{ .api = .rest, .status = 429, .body = "{\"message\":\"" ++ message ++ "\"}", .limited = true },
        .{ .api = .rest, .status = 403, .body = "{\"message\":\"" ++ message ++ "\"}", .limited = true },
        .{ .api = .graphql, .status = 200, .body = "{\"errors\":[{\"type\":\"RATE_LIMITED\",\"message\":\"" ++ message ++ "\"}]}", .limited = true },
        .{ .api = .graphql, .status = 403, .body = "{\"message\":\"Secondary rate limit\"}", .limited = true },
        .{ .api = .graphql, .status = 200, .body = "{\"data\":{\"message\":\"" ++ message ++ "\"}}", .limited = false },
        .{ .api = .rest, .status = 200, .body = "{\"message\":\"" ++ message ++ "\"}", .limited = false },
        .{ .api = .rest, .status = 403, .body = "{\"message\":\"Resource not accessible\"}", .limited = false },
    }) |case| {
        var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer memory.deinit();
        const arena = memory.allocator();
        const secret: transport.Secret = .{ .bytes = try arena.dupe(u8, "fixture-secret") };
        var cancel = std.atomic.Value(bool).init(false);
        var limits: Limits = .{};
        var cache = Cache.init(std.testing.allocator);
        defer cache.clear();
        var client: Client = .{ .cache = &cache, .login = "a", .io = std.testing.io, .secret = &secret, .limits = &limits, .deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake), .cancel = &cancel, .memory = arena, .origin = null };
        const now = client.currentTime();
        const result = client.inspect(case.api, .{ .status = case.status, .rate_remaining = if (case.limited) try arena.dupe(u8, "0") else null, .body = try arena.dupe(u8, case.body) });
        if (case.limited) try std.testing.expectError(error.RateLimited, result) else try result;
        for ([_]Budget{ .rest, .graphql }) |budget| try std.testing.expectEqual(case.limited, limits.blockedUntil(budget, now) != null);
    }
}
