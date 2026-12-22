const std = @import("std");
const watch = @import("github_pr_watch.zig");
const workflow = @import("github_workflow_attempt.zig");
const wire = @import("github_ci_wire.zig");
const poll = @import("github_workflow_poll.zig");
const Read = poll.Read;
const Reply = poll.Reply;
const Value = std.json.Value;

pub fn retryExact(err: anyerror) bool {
    return switch (err) {
        error.InvalidResponse, error.AccessDenied, error.HttpFailure, error.RequestFailed => true,
        else => false,
    };
}

const Observation = @import("github_sample.zig").Observation;

pub fn RunReader(comptime Client: type) type {
    return struct {
        arena: std.mem.Allocator,
        client: Client,
        pr: watch.PrKey,
        current: std.AutoHashMapUnmanaged(u64, Value) = .empty,
        exact: std.AutoHashMapUnmanaged(workflow.Attempt.Key, ?Observation) = .empty,

        pub fn recovered(self: *const @This(), key: workflow.Attempt.Key) !Observation {
            return (self.exact.get(key) orelse return error.InvalidResponse) orelse error.InvalidResponse;
        }

        pub fn attempted(self: *const @This(), key: workflow.Attempt.Key) bool {
            return self.exact.contains(key);
        }

        pub fn observed(self: *const @This(), run: workflow.RunId) !Observation {
            const row = self.current.get(@backingInt(run)) orelse return error.InvalidResponse;
            return wire.observation(self.arena, .workflow_run, row, false);
        }

        pub fn read(self: *@This(), request: Read) !?Reply {
            if (request == .rest and request.rest == .exact_attempt) try self.exact.put(self.arena, request.rest.exact_attempt, null);
            return self.fetch(request) catch |err| {
                if (request == .rest and request.rest == .runs) return err;
                if (request == .rollup and err == error.RateLimited) return null;
                if (retryExact(err)) return null;
                return err;
            };
        }

        fn fetch(self: *@This(), request: Read) anyerror!Reply {
            const a = self.arena;
            var response: @import("github_transport.zig").Response = switch (request) {
                .rest => |rest| try self.client.get(a, .{ .resource = try rest.path(a, self.pr) }),
                .rollup => |query| try self.client.graphql(a, .{ .workflow_rollup = .{ .pr = self.pr, .rollup = query } }),
            };
            defer response.deinit(a);
            const value = try @import("github_pages.zig").decode(Value, a, response);
            if (request == .rest) switch (request.rest) {
                .runs => {
                    const runs = try wire.field(value, "workflow_runs");
                    if (runs != .array) return error.InvalidResponse;
                    for (runs.array.items) |row| try self.current.put(a, try wire.id(row, "id"), row);
                },
                .exact_attempt => |key| try self.exact.put(a, key, try wire.observation(a, .workflow_run, value, false)),
                .candidates => {},
            };
            return .{
                .value = value,
                .link = if (response.link) |header| try a.dupe(u8, header) else null,
                .redirected_repo = if (response.redirected_repo) |path| try a.dupe(u8, path) else null,
            };
        }
    };
}
