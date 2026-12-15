const std = @import("std");
const transport = @import("github_transport.zig");
const Reply = @import("github_reply.zig").Reply;
const Allocator = std.mem.Allocator;
const Response = transport.Response;
const test_hooks = @import("builtin").is_test or @import("build_options").test_pauses;

pub const Client = struct {
    io: std.Io,
    secret: *const transport.Secret,
    deadline: transport.Deadline,
    cancel: transport.Cancel,
    origin: if (test_hooks) ?[]const u8 else void,
    cache: std.StringHashMapUnmanaged(Response) = .empty,
    memory: Allocator,
    retry_at: ?i64 = null,
    revoked: bool = false,

    runs: ?[]const @import("github_sample.zig").Observation = null,

    pub fn rememberRuns(self: *Client, runs: []const @import("github_sample.zig").Observation) void {
        self.runs = runs;
    }

    pub fn get(self: *Client, arena: Allocator, endpoint: transport.Endpoint) !Response {
        var buffer: transport.Endpoint.PathBuffer = undefined;
        const path = try endpoint.path(&buffer);
        if (self.cache.get(path)) |saved| return clone(arena, saved);
        if (self.retry_at != null) return error.RateLimited;
        const response = if (test_hooks and self.origin != null)
            try transport.getForTest(arena, self.io, self.secret, endpoint, null, self.deadline, self.cancel, self.origin.?)
        else
            try transport.get(arena, self.io, self.secret, endpoint, null, self.deadline, self.cancel);
        errdefer {
            var dropped = response;
            dropped.deinit(arena);
        }
        try self.inspect(response);
        if (response.status == 200 and self.cache.count() < 8 and response.body.len <= 512 * 1024) {
            try self.cache.put(self.memory, try self.memory.dupe(u8, path), try clone(self.memory, response));
        }
        return response;
    }

    pub fn graphql(self: *Client, arena: Allocator, request: transport.GraphqlRequest) !Response {
        if (self.retry_at != null) return error.RateLimited;
        var response = if (test_hooks and self.origin != null)
            try transport.readGraphqlForTest(arena, self.io, self.secret, request, self.deadline, self.cancel, self.origin.?)
        else
            try transport.readGraphql(arena, self.io, self.secret, request, self.deadline, self.cancel);
        errdefer response.deinit(arena);
        try self.inspect(response);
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

    fn inspect(self: *Client, response: Response) !void {
        const reply: Reply = .{ .status = response.status, .retry_after = response.retry_after, .rate_remaining = response.rate_remaining, .rate_reset = response.rate_reset };
        if (response.status == 401) self.revoked = true;
        if (reply.exhausted() or response.status == 429 or response.retry_after != null) {
            const now: i64 = @intCast(std.Io.Clock.real.now(self.io).toSeconds());
            self.retry_at = @max(self.retry_at orelse now, reply.retryAt(now) orelse now + 60);
        }
        if (@import("github_observation.zig").reflects(self.secret.bytes, &.{ response.body, response.link, response.etag })) return error.InvalidResponse;
    }
};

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
    var client: Client = .{
        .io = std.testing.io,
        .secret = &secret,
        .deadline = std.Io.Clock.Timestamp.now(std.testing.io, .awake),
        .cancel = &cancel,
        .memory = arena,
        .origin = "http://127.0.0.1:1",
    };
    try client.inspect(.{ .status = 200, .body = try arena.dupe(u8, "{}"), .rate_remaining = try arena.dupe(u8, "0") });
    try std.testing.expectError(error.RateLimited, client.get(arena, .identity));
    try std.testing.expectError(error.RateLimited, client.graphql(arena, .{ .merge_queue = .{ .owner = "org", .repo = "project", .number = 42 } }));
}
