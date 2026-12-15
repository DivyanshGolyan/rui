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

pub const Pages = struct {
    arena: Allocator,
    target: Target,
    path: Text,
    page: usize = 1,
    repository_id: ?u64 = null,
    done: bool = false,

    pub fn init(arena: Allocator, target: Target, path: Text) !Pages {
        return .{ .arena = arena, .target = target, .path = path };
    }

    fn repositoryId(self: Pages, client: anytype) !u64 {
        const path = try fmt(self.arena, "/repos/{s}/{s}", .{ self.target.owner, self.target.repo });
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
