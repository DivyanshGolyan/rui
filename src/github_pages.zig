const std = @import("std");
const transport = @import("github_transport.zig");
const Target = @import("github_target.zig").Target;
const link = @import("github_rest_link.zig");
const watch = @import("github_pr_watch.zig");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const invalid = error.InvalidResponse;
const fmt = std.fmt.allocPrint;

pub fn decode(comptime T: type, arena: Allocator, response: transport.Response) !T {
    try response.reply().admit();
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

pub const Repository = struct {
    const origin = "https://github.com/";
    const Url = @import("bounded.zig").Bounded(@import("github_pr_watch_descriptor.zig").max_url_bytes);

    base: Text,
    id: ?u64 = null,
    web: Url = .{},

    fn fullName(self: *const Repository) ?Text {
        return std.mem.cutPrefix(u8, self.web.slice(), origin);
    }

    fn bind(self: *Repository, name: Text) !void {
        if (self.fullName()) |previous| {
            if (!std.ascii.eqlIgnoreCase(previous, name)) return invalid;
            return;
        }
        const url = std.fmt.bufPrint(&self.web.bytes, origin ++ "{s}", .{name}) catch return invalid;
        const target = @import("github_target.zig").parse(url) catch return invalid;
        if (target.kind() != .repository) return invalid;
        self.web.len = url.len;
    }

    pub fn lookup(client: anytype, arena: Allocator, base: Text) !link.Repository {
        var reply: transport.Response = try client.get(arena, .{ .resource = base });
        defer reply.deinit(arena);
        return verify(arena, base, reply);
    }

    pub fn verify(arena: Allocator, base: Text, reply: transport.Response) !link.Repository {
        const repo = try decode(struct { id: u64, full_name: Text }, arena, reply);
        const identity: link.Repository = .{ .name = repo.full_name, .id = repo.id };
        if (repo.id == 0 or !identity.matches(reply.redirected_repo orelse base)) return invalid;
        return identity;
    }

    fn resolve(self: *Repository, arena: Allocator, client: anytype) !void {
        const repo = try client.repository(arena, self.base);
        try self.bind(repo.name.?);
        self.id = repo.id;
    }

    pub fn read(self: *Repository, arena: Allocator, client: anytype, path: Text) !transport.Response {
        var reply: transport.Response = try client.get(arena, .{ .resource = path });
        errdefer reply.deinit(arena);
        if (reply.status != 200) return reply;
        if (reply.redirected_repo) |prefix| {
            if (self.id == null) try self.resolve(arena, client);
            const identity: link.Repository = .{ .name = self.fullName(), .id = self.id };
            if (!identity.matches(prefix)) return invalid;
        } else try self.bind(self.base["/repos/".len..]);
        return reply;
    }
};

pub const Pages = struct {
    arena: Allocator,
    path: Text,
    repository: *Repository,
    page: usize = 1,
    done: bool = false,

    pub fn init(arena: Allocator, target: Target, path: Text) !Pages {
        const rest = std.mem.cutPrefix(u8, path, "/repos/") orelse return error.InvalidTarget;
        var parts = std.mem.splitScalar(u8, rest, '/');
        const owner = parts.next() orelse return error.InvalidTarget;
        const repo = parts.next() orelse return error.InvalidTarget;
        if (!std.ascii.eqlIgnoreCase(owner, target.owner) or !std.ascii.eqlIgnoreCase(repo, target.repo)) return error.InvalidTarget;
        const end = parts.index orelse return error.InvalidTarget;
        const repository = try arena.create(Repository);
        repository.* = .{ .base = path[0 .. "/repos/".len + end - 1] };
        return .{ .arena = arena, .path = path, .repository = repository };
    }

    pub fn next(self: *Pages, comptime T: type, client: anytype) !?[]const T {
        if (self.done) return null;
        if (self.page > watch.observation_page_limit) return error.IncompleteObservation;
        const arena = self.arena;
        const path = try fmt(arena, "{s}{s}per_page={d}&page={d}", .{ self.path, if (std.mem.indexOfScalar(u8, self.path, '?') == null) "?" else "&", link.page_size, self.page });
        const repo = self.repository;
        var reply = try repo.read(arena, client, path);
        defer reply.deinit(arena);
        const rows = try decode([]const T, arena, reply);
        if (rows.len > link.page_size) return invalid;
        if (reply.link) |header| {
            if (repo.id == null and std.mem.indexOf(u8, header, "/repositories/") != null) try repo.resolve(arena, client);
            const aliases: link.Aliases = .{
                .redirected = reply.redirected_repo,
                .name = repo.fullName(),
                .id = repo.id,
            };
            self.done = !try link.validate(header, path, aliases, .{ .sequential = self.page });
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
    redirected_repo: ?Text = null,
    page_repo: ?Text = null,
    status: u16 = 200,

    const path = "/repos/a/b/issues";
    const named = "<https://api.github.com/repos/a/b/issues?per_page=100&page=2>; rel=\"next\"";
    const numeric = "<https://api.github.com/repositories/44/issues?per_page=100&page=2>; rel=\"next\"";

    fn pages(a: Allocator) !Pages {
        return Pages.init(a, try @import("github_target.zig").parse("https://github.com/a/b"), path);
    }

    pub const repository = Repository.lookup;

    fn get(self: Fixture, a: Allocator, endpoint: transport.Endpoint) !transport.Response {
        if (std.mem.eql(u8, endpoint.resource, "/repos/a/b")) {
            return .{
                .status = 200,
                .body = try a.dupe(u8, self.metadata orelse return error.UnexpectedLookup),
                .redirected_repo = if (self.redirected_repo) |repo| try a.dupe(u8, repo) else null,
            };
        }
        if (!std.mem.startsWith(u8, endpoint.resource, path ++ "?per_page=100&page=")) return error.UnexpectedPath;
        return .{ .status = self.status, .body = try a.dupe(u8, self.body), .redirected_repo = if (self.page_repo) |repo| try a.dupe(u8, repo) else null, .link = if (self.header) |h| try a.dupe(u8, h) else null };
    }
};

test "GitHub pages validate numeric aliases and retain decoded strings after wiping responses" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    for ([_]Fixture{
        .{ .body = "[\"first\"]", .header = Fixture.named },
        .{ .body = "[\"first\"]", .header = Fixture.numeric, .metadata = "{\"id\":44,\"full_name\":\"A/B\"}" },
        .{ .body = "[\"first\"]", .header = Fixture.numeric, .metadata = "{\"id\":44,\"full_name\":\"a/c\"}", .page_repo = "/repos/a/c", .redirected_repo = "/repos/a/c" },
        .{ .body = "[\"first\"]", .header = Fixture.numeric, .metadata = "{\"id\":44,\"full_name\":\"a/c\"}", .page_repo = "/repos/a/c", .redirected_repo = "/repositories/44" },
    }) |client| {
        var pages = try Fixture.pages(a);
        const rows = (try pages.next(Text, client)).?;
        try std.testing.expectEqualStrings("first", rows[0]);
        try std.testing.expectEqual(0, (try pages.next(Text, Fixture{ .page_repo = client.page_repo })).?.len);
        try std.testing.expect(try pages.next(Text, Fixture{}) == null);
    }
    var pages = try Fixture.pages(a);
    var client = Fixture{ .body = "[1]", .header = Fixture.numeric, .metadata = "{\"id\":44,\"full_name\":\"a/c\"}" };
    try std.testing.expectError(invalid, pages.next(u8, client));
    client.metadata = "{\"id\":43,\"full_name\":\"a/b\"}";
    try std.testing.expectError(error.InvalidLink, pages.next(u8, client));
}

test "GitHub pages require a verified repository even without a continuation" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var pages = try Fixture.pages(a);
    const client: Fixture = .{ .page_repo = "/repositories/45", .metadata = "{\"id\":44,\"full_name\":\"a/b\"}" };
    try std.testing.expectError(invalid, pages.next(u8, client));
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

test "GitHub GET redirects preserve pagination, final replies and the original API origin" {
    const Peer = @import("http").testing.Peer;
    const first = "/repositories/44/issues?per_page=100&page=1";
    const second = "/repos/new/name/issues?per_page=100&page=2";
    const Reads = struct {
        peer: *Peer,
        other: *Peer,
        origin: Text,
        deadline: transport.Deadline,
        cancel: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        const secret: transport.Secret = .{ .bytes = @constCast("synthetic") };

        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            const other: *Peer = @ptrCast(@alignCast(peer.options.context.?));
            const path = stream.path.items;
            if (std.mem.eql(u8, path, "/repos/a/b")) return peer.respondHeaders(stream, 301, "", &.{.{ .name = "location", .value = "/repositories/44" }});
            if (std.mem.eql(u8, path, "/repositories/44")) return peer.respond(stream, 200, "{\"id\":44,\"full_name\":\"new/name\"}");
            if (std.mem.eql(u8, path, Fixture.path ++ "?per_page=100&page=1")) return peer.respondHeaders(stream, 301, "moved", &.{.{ .name = "location", .value = first }});
            if (std.mem.eql(u8, path, first)) return peer.respondHeaders(stream, 200, "[1]", &.{.{ .name = "link", .value = Fixture.numeric }});
            if (std.mem.eql(u8, path, Fixture.path ++ "?per_page=100&page=2")) return peer.respondHeaders(stream, 302, "", &.{.{ .name = "location", .value = "../../new/name/issues?per_page=100&page=2" }});
            if (std.mem.eql(u8, path, second)) return peer.respondHeaders(stream, 200, "[2]", &.{.{ .name = "link", .value = "<https://api.github.com/repos/new/name/issues?per_page=100&page=1>; rel=\"prev\"" }});
            if (std.mem.eql(u8, path, "/repos/a/b/limits")) return peer.respondHeaders(stream, 308, "", &.{.{ .name = "location", .value = "/moved/limits" }});
            if (std.mem.eql(u8, path, "/moved/limits")) return peer.respondHeaders(stream, 307, "", &.{.{ .name = "location", .value = "again" }});
            if (std.mem.eql(u8, path, "/moved/again")) return peer.respondHeaders(stream, 403, "{}", &.{.{ .name = "retry-after", .value = "90" }});
            if (std.mem.eql(u8, path, "/graphql")) return peer.respondHeaders(stream, 307, "", &.{.{ .name = "location", .value = "/user" }});
            if (std.mem.eql(u8, path, "/user")) return peer.respondHeaders(stream, 307, "", &.{.{ .name = "location", .value = other.url() }});
            peer.respond(stream, 404, "");
        }

        pub const repository = Repository.lookup;

        fn get(self: *@This(), a: Allocator, endpoint: transport.Endpoint) !transport.Response {
            return transport.getForTest(a, std.testing.io, &secret, endpoint, null, self.deadline, &self.cancel, self.origin);
        }

        fn run(self: *@This()) anyerror!void {
            defer self.done.store(true, .release);
            var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer storage.deinit();
            const a = storage.allocator();
            var pages = try Fixture.pages(a);
            for ([_]u8{ 1, 2 }) |number| try std.testing.expectEqualSlices(u8, &.{number}, (try pages.next(u8, self)).?);
            try std.testing.expect(try pages.next(u8, self) == null);
            var limited = try self.get(std.testing.allocator, .{ .resource = "/repos/a/b/limits" });
            defer limited.deinit(std.testing.allocator);
            try std.testing.expectError(error.RateLimited, decode(std.json.Value, a, limited));
            try std.testing.expectError(error.CrossOriginRedirectRefused, self.get(std.testing.allocator, .identity));
            var post = try transport.readMergeQueueForTest(a, std.testing.io, &secret, .{ .owner = "a", .repo = "b", .number = 1 }, self.deadline, &self.cancel, self.origin);
            defer post.deinit(a);
            try std.testing.expectEqual(307, post.status);
        }

        fn step(self: *@This()) !bool {
            try self.peer.pump();
            try self.other.pump();
            return self.done.load(.acquire);
        }
    };
    const io = std.testing.io;
    const other = try Peer.start(std.testing.allocator, .{});
    defer other.stop();
    const peer = try Peer.start(std.testing.allocator, .{ .on_request = Reads.respond, .context = other });
    defer peer.stop();
    var reads: Reads = .{
        .peer = peer,
        .other = other,
        .origin = peer.url()[0 .. peer.url().len - "/v1/responses".len],
        .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }),
    };
    var pending = try std.Io.concurrent(io, Reads.run, .{&reads});
    @import("test_poll").waitUntil(io, reads.deadline, &reads, Reads.step) catch |err| {
        reads.cancel.store(true, .release);
        _ = pending.cancel(io) catch {};
        return err;
    };
    try pending.await(io);
    try std.testing.expectEqual(0, other.seen.connections);
    try std.testing.expectEqual(11, peer.seen.requests);
}
