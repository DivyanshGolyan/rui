const std = @import("std");
const transport = @import("github_transport.zig");
const Reply = @import("github_reply.zig").Reply;
const Target = @import("github_target.zig").Target;
const link = @import("github_rest_link.zig");
const watch = @import("github_pr_watch.zig");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const invalid = error.InvalidResponse;
const fmt = std.fmt.allocPrint;

pub fn decode(comptime T: type, arena: Allocator, response: transport.Response) !T {
    const reply: Reply = .{ .status = response.status, .retry_after = response.retry_after, .rate_remaining = response.rate_remaining, .rate_reset = response.rate_reset };
    try reply.admit();
    return std.json.parseFromSliceLeaky(T, arena, response.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return invalid,
    };
}

pub fn graphql(arena: Allocator, client: anytype, request: transport.GraphqlRequest) !std.json.Value {
    var response = try client.graphql(arena, request);
    defer response.deinit(arena);
    const root = try decode(std.json.Value, arena, response);
    if (@import("github_observation.zig").graphqlRateLimited(root)) return error.RateLimited;
    if (root != .object or root.object.contains("errors")) return invalid;
    return root;
}

pub const Pages = struct {
    arena: Allocator,
    path: Text,
    repository_end: usize,
    page: usize = 1,
    repository_id: ?u64 = null,
    done: bool = false,

    pub fn init(arena: Allocator, target: Target, path: Text) !Pages {
        const rest = std.mem.cutPrefix(u8, path, "/repos/") orelse return error.InvalidTarget;
        var parts = std.mem.splitScalar(u8, rest, '/');
        const owner = parts.next() orelse return error.InvalidTarget;
        const repo = parts.next() orelse return error.InvalidTarget;
        if (!std.ascii.eqlIgnoreCase(owner, target.owner) or !std.ascii.eqlIgnoreCase(repo, target.repo)) return error.InvalidTarget;
        const end = parts.index orelse return error.InvalidTarget;
        return .{ .arena = arena, .path = path, .repository_end = "/repos/".len + end - 1 };
    }

    fn repositoryId(self: Pages, client: anytype) !u64 {
        const path = self.path[0..self.repository_end];
        var reply: transport.Response = try client.get(self.arena, .{ .resource = path });
        defer reply.deinit(self.arena);
        const repo = try decode(struct { id: u64, full_name: Text }, self.arena, reply);
        if (repo.id == 0 or !std.ascii.eqlIgnoreCase(repo.full_name, path["/repos/".len..])) return invalid;
        return repo.id;
    }

    pub fn next(self: *Pages, comptime T: type, client: anytype) !?[]const T {
        if (self.done) return null;
        if (self.page > watch.observation_page_limit) return error.IncompleteObservation;
        const arena = self.arena;
        const path = try fmt(arena, "{s}{s}per_page={d}&page={d}", .{ self.path, if (std.mem.indexOfScalar(u8, self.path, '?') == null) "?" else "&", link.page_size, self.page });
        var reply: transport.Response = try client.get(arena, .{ .resource = path });
        defer reply.deinit(arena);
        const rows = try decode([]const T, arena, reply);
        if (rows.len > link.page_size) return invalid;
        if (reply.link) |header| {
            if (self.repository_id == null and std.mem.indexOf(u8, header, "/repositories/") != null) self.repository_id = try self.repositoryId(client);
            self.done = !try link.validate(header, path, self.repository_id, .{ .sequential = self.page });
            if (!self.done and rows.len == 0) return invalid;
        } else self.done = rows.len < link.page_size;
        self.page += 1;
        return rows;
    }
};

const Fixture = struct {
    body: Text = "[]",
    header: ?Text = null,
    metadata: ?Text = null,
    status: u16 = 200,

    const path = "/repos/a/b/issues";
    const named = "<https://api.github.com/repos/a/b/issues?per_page=100&page=2>; rel=\"next\"";
    const numeric = "<https://api.github.com/repositories/44/issues?per_page=100&page=2>; rel=\"next\"";

    fn pages(a: Allocator) !Pages {
        return Pages.init(a, try @import("github_target.zig").parse("https://github.com/a/b"), path);
    }

    fn get(self: Fixture, a: Allocator, endpoint: transport.Endpoint) !transport.Response {
        if (std.mem.eql(u8, endpoint.resource, "/repos/a/b")) {
            return .{ .status = 200, .body = try a.dupe(u8, self.metadata orelse return error.UnexpectedLookup) };
        }
        if (!std.mem.startsWith(u8, endpoint.resource, path ++ "?per_page=100&page=")) return error.UnexpectedPath;
        return .{ .status = self.status, .body = try a.dupe(u8, self.body), .link = if (self.header) |h| try a.dupe(u8, h) else null };
    }
};

test "GitHub pages validate numeric aliases and retain decoded strings after wiping responses" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    for ([_]Fixture{
        .{ .body = "[\"first\"]", .header = Fixture.named },
        .{ .body = "[\"first\"]", .header = Fixture.numeric, .metadata = "{\"id\":44,\"full_name\":\"A/B\"}" },
    }) |client| {
        var pages = try Fixture.pages(a);
        const rows = (try pages.next(Text, client)).?;
        try std.testing.expectEqualStrings("first", rows[0]);
        try std.testing.expectEqual(0, (try pages.next(Text, Fixture{})).?.len);
        try std.testing.expect(try pages.next(Text, Fixture{}) == null);
    }
    var pages = try Fixture.pages(a);
    var client = Fixture{ .body = "[1]", .header = Fixture.numeric, .metadata = "{\"id\":44,\"full_name\":\"a/c\"}" };
    try std.testing.expectError(invalid, pages.next(u8, client));
    client.metadata = "{\"id\":43,\"full_name\":\"a/b\"}";
    try std.testing.expectError(error.InvalidLink, pages.next(u8, client));
}

test "GitHub pages distinguish empty, full, oversized and incomplete lists" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const data: [link.page_size + 1]u8 = @splat(1);
    const full = try std.json.Stringify.valueAlloc(a, data[0..link.page_size], .{ .emit_strings_as_arrays = true });
    const large = try std.json.Stringify.valueAlloc(a, &data, .{ .emit_strings_as_arrays = true });
    for ([_]?Text{ null, Fixture.named }) |header| {
        var pages = try Fixture.pages(a);
        try std.testing.expectError(invalid, pages.next(u8, Fixture{ .body = large, .header = header }));
        try std.testing.expectEqual(link.page_size, (try pages.next(u8, Fixture{ .body = full, .header = header })).?.len);
        try std.testing.expectEqual(0, (try pages.next(u8, Fixture{})).?.len);
        try std.testing.expect(try pages.next(u8, Fixture{}) == null);
    }
    var pages = try Fixture.pages(a);
    try std.testing.expectError(invalid, pages.next(u8, Fixture{ .header = Fixture.named }));
    for (0..watch.observation_page_limit) |_| _ = try pages.next(u8, Fixture{ .body = full });
    try std.testing.expectError(error.IncompleteObservation, pages.next(u8, Fixture{}));
}

test "GitHub pages reject HTTP failures and malformed JSON without advancing" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    var pages = try Fixture.pages(storage.allocator());
    try std.testing.expectError(error.RateLimited, pages.next(u8, Fixture{ .status = 429 }));
    try std.testing.expectError(invalid, pages.next(u8, Fixture{ .body = "[" }));
    try std.testing.expectEqual(1, (try pages.next(u8, Fixture{ .body = "[1]", .header = Fixture.named })).?.len);
}

test "GitHub pages reject conflicting repository inputs before named or numeric continuation" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const parse = @import("github_target.zig").parse;
    const target = try parse("https://github.com/a/b");
    for ([_]Text{ "/repos/a/c/issues", "/repos/a/bot/issues", "/repos/c/b/issues", "/repositories/44/issues" }) |path| {
        try std.testing.expectError(error.InvalidTarget, Pages.init(a, target, path));
    }
    const other = try parse("https://github.com/a/c");
    try std.testing.expectError(error.InvalidTarget, Pages.init(a, other, Fixture.path));
}

test "GitHub GraphQL replies separate a rate limit from other errors and malformed roots" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const Client = struct {
        body: Text,

        fn graphql(self: @This(), arena: Allocator, _: transport.GraphqlRequest) !transport.Response {
            return .{ .status = 200, .body = try arena.dupe(u8, self.body) };
        }
    };
    const request: transport.GraphqlRequest = .{ .merge_queue = .{ .owner = "a", .repo = "b", .number = 1 } };
    for ([_]struct { body: Text, err: anyerror }{
        .{ .body = "{\"errors\":[{\"type\":\"RATE_LIMITED\"}]}", .err = error.RateLimited },
        .{ .body = "{\"data\":{},\"errors\":[{\"type\":\"FORBIDDEN\"}]}", .err = invalid },
        .{ .body = "[]", .err = invalid },
    }) |case| try std.testing.expectError(case.err, graphql(a, Client{ .body = case.body }, request));
}
