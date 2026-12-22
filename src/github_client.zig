const std = @import("std");
const transport = @import("github_transport.zig");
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
        if (reply.secondary()) {
            const retry: Reply = .{ .status = reply.status, .retry_after = reply.retry_after };
            const reset = if (reply.exhausted()) reply.retryAt(now) else null;
            const shared = retry.retryAt(now) orelse reset orelse now +| 60;
            self.rest = @max(self.rest, shared);
            self.graphql = @max(self.graphql, shared);
        }
        if (reply.exhausted() or reply.body_limit == .primary) {
            const deadline = reply.retryAt(now) orelse now +| 60;
            switch (api) {
                .rest => self.rest = @max(self.rest, deadline),
                .graphql => self.graphql = @max(self.graphql, deadline),
            }
        }
    }
};

pub const Client = struct {
    io: std.Io,
    secret: *const transport.Secret,
    deadline: transport.Deadline,
    cancel: transport.Cancel,
    origin: if (test_hooks) ?[]const u8 else void,
    cache: std.StringHashMapUnmanaged(Response) = .empty,
    memory: Allocator,
    limits: *Limits,
    revoked: bool = false,
    poll_time: i64 = 0,
    last_request: Budget = .rest,

    fn currentTime(self: *Client) i64 {
        return @max(self.poll_time, @as(i64, @intCast(std.Io.Clock.real.now(self.io).toSeconds())));
    }

    pub fn endPoll(self: *Client) void {
        var it = self.cache.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.deinit(self.memory);
            self.memory.free(entry.key_ptr.*);
        }
        self.cache.deinit(self.memory);
        self.cache = .empty;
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
        var buffer: transport.Endpoint.PathBuffer = undefined;
        const path = try endpoint.path(&buffer);
        if (!self.revoked) if (self.cache.get(path)) |saved| return clone(arena, saved);
        return self.fetch(arena, endpoint, path);
    }

    pub fn getFresh(self: *Client, arena: Allocator, endpoint: transport.Endpoint) !Response {
        var buffer: transport.Endpoint.PathBuffer = undefined;
        const path = try endpoint.path(&buffer);
        if (self.cache.fetchRemove(path)) |old| {
            var response = old.value;
            response.deinit(self.memory);
            self.memory.free(old.key);
        }
        return self.fetch(arena, endpoint, path);
    }

    fn fetch(self: *Client, arena: Allocator, endpoint: transport.Endpoint, path: []const u8) !Response {
        try self.check(.rest);
        const response = if (test_hooks and self.origin != null)
            try transport.getForTest(arena, self.io, self.secret, endpoint, null, self.deadline, self.cancel, self.origin.?)
        else
            try transport.get(arena, self.io, self.secret, endpoint, null, self.deadline, self.cancel);
        errdefer {
            var dropped = response;
            dropped.deinit(arena);
        }
        try self.inspect(.rest, response);
        if (response.status == 200 and self.cache.count() < 8 and response.body.len <= 512 * 1024) {
            try self.cache.put(self.memory, try self.memory.dupe(u8, path), try clone(self.memory, response));
        }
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

    pub fn verify(self: *Client, login: []const u8) !void {
        var response = try self.get(self.memory, .identity);
        defer response.deinit(self.memory);
        const reply: Reply = .{ .status = response.status, .retry_after = response.retry_after, .rate_remaining = response.rate_remaining, .rate_reset = response.rate_reset };
        try reply.admit();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, self.memory, response.body, .{});
        if (!@import("github_observation.zig").sameLogin(parsed, login)) return error.AuthenticationFailed;
    }

    fn inspect(self: *Client, api: Api, response: Response) !void {
        if (response.status == 401) self.revoked = true;
        const reply: Reply = .{
            .status = response.status,
            .retry_after = response.retry_after,
            .rate_remaining = response.rate_remaining,
            .rate_reset = response.rate_reset,
            .body_limit = try bodyLimit(self.memory, api, response),
        };
        self.limits.observe(api, reply, self.currentTime());
        if (@import("github_observation.zig").reflects(self.secret.bytes, &.{ response.body, response.link, response.etag })) return error.InvalidResponse;
        if (reply.body_limit != null) try reply.admit();
    }
};

fn bodyLimit(arena: Allocator, api: Api, response: Response) !?Reply.Limit {
    if (response.status != 403 and !(api == .graphql and response.status == 200)) return null;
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

fn clone(arena: Allocator, response: Response) !Response {
    var copy: Response = .{ .status = response.status, .body = try arena.dupe(u8, response.body) };
    inline for (.{ "etag", "link", "retry_after", "rate_remaining", "rate_reset" }) |key| {
        if (@field(response, key)) |value| @field(copy, key) = try arena.dupe(u8, value);
    }
    return copy;
}

test "GitHub exhausted REST response blocks uncached followup requests" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const secret: transport.Secret = .{ .bytes = try arena.dupe(u8, "fixture") };
    var limits: Limits = .{};
    var client: Client = .{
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
    try client.cache.put(arena, try arena.dupe(u8, pull.resource), .{ .status = 200, .body = try arena.dupe(u8, "old head") });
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
        var client: Client = .{ .io = std.testing.io, .secret = &secret, .limits = &limits, .deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake), .cancel = &cancel, .memory = arena, .origin = null };
        const now = client.currentTime();
        const result = client.inspect(case.api, .{ .status = case.status, .body = try arena.dupe(u8, case.body) });
        if (case.limited) try std.testing.expectError(error.RateLimited, result) else try result;
        for ([_]Budget{ .rest, .graphql }) |budget| try std.testing.expectEqual(case.limited, limits.blockedUntil(budget, now) != null);
    }
}
