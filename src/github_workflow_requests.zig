const std = @import("std");
const watch = @import("github_pr_watch.zig");
const attempt = @import("github_workflow_attempt.zig");

pub const Read = union(enum) { rest: Rest, rollup: Rollup };

pub const Rest = union(enum) {
    runs: struct { head: watch.Digest, page: u8 },
    exact_attempt: attempt.Attempt.Key,
    candidates: struct { source_owner: []const u8, source_ref: []const u8, page: u8 },

    /// Returns an owned API path for a GET against the transport's fixed origin.
    pub fn path(self: Rest, allocator: std.mem.Allocator, pr: watch.PrKey) ![]u8 {
        try validatePr(pr);
        return switch (self) {
            .runs => |v| blk: {
                try validatePage(v.page);
                break :blk std.fmt.allocPrint(allocator, "/repos/{s}/{s}/actions/runs?event=pull_request&head_sha={s}&per_page={d}&page={d}", .{ pr.owner, pr.repo, std.fmt.bytesToHex(v.head, .lower), watch.observation_page_size, v.page });
            },
            .exact_attempt => |key| blk: {
                if (@backingInt(key.run) == 0 or @backingInt(key.number) == 0) return error.InvalidAttempt;
                break :blk std.fmt.allocPrint(allocator, "/repos/{s}/{s}/actions/runs/{d}/attempts/{d}", .{ pr.owner, pr.repo, @backingInt(key.run), @backingInt(key.number) });
            },
            .candidates => |v| blk: {
                try validatePage(v.page);
                try validatePr(.{ .owner = v.source_owner, .repo = pr.repo, .number = pr.number });
                var encoded: [3 * max_ref_bytes]u8 = undefined;
                const ref = try encodeRef(v.source_ref, &encoded);
                break :blk std.fmt.allocPrint(allocator, "/repos/{s}/{s}/pulls?state=all&head={s}%3A{s}&per_page={d}&page={d}", .{ pr.owner, pr.repo, v.source_owner, ref, watch.observation_page_size, v.page });
            },
        };
    }
};

const max_ref_bytes = 1024;
const max_cursor_bytes = 1024;

pub fn validatePr(pr: watch.PrKey) !void {
    if (pr.owner.len > 39 or pr.repo.len > 100) return error.InvalidTarget;
    var buf: [185]u8 = undefined;
    const url = std.fmt.bufPrint(&buf, "https://github.com/{s}/{s}/pull/{d}", .{ pr.owner, pr.repo, pr.number }) catch unreachable;
    _ = watch.parseUrl(url) catch return error.InvalidTarget;
}

fn validatePage(page: u8) !void {
    if (page == 0 or page > watch.observation_page_limit) return error.InvalidPage;
}

fn encodeRef(ref: []const u8, buf: *[3 * max_ref_bytes]u8) ![]const u8 {
    if (ref.len == 0 or ref.len > max_ref_bytes) return error.InvalidRef;
    var end: usize = 0;
    const hex = "0123456789ABCDEF";
    for (ref) |c| {
        if (c <= ' ' or c == 127 or c == ':') return error.InvalidRef;
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            buf[end] = c;
            end += 1;
        } else {
            buf[end..][0..3].* = .{ '%', hex[c >> 4], hex[c & 15] };
            end += 3;
        }
    }
    return buf[0..end];
}

const rollup_query =
    \\query PullRequestWorkflowRollup($owner: String!, $repo: String!, $number: Int!, $first: Int!, $after: String) {
    \\  repository(owner: $owner, name: $repo) {
    \\    pullRequest(number: $number) {
    \\      number
    \\      headRefOid
    \\      statusCheckRollup {
    \\        commit { oid }
    \\        contexts(first: $first, after: $after) {
    \\          totalCount
    \\          pageInfo { hasNextPage endCursor }
    \\          nodes {
    \\            __typename
    \\            ... on CheckRun { checkSuite { databaseId workflowRun { databaseId } } }
    \\          }
    \\        }
    \\      }
    \\    }
    \\  }
    \\}
;

pub const Rollup = struct {
    page: u8,
    after: ?[]const u8 = null,

    /// Returns an owned JSON body for the transport's fixed /graphql endpoint.
    pub fn body(self: Rollup, allocator: std.mem.Allocator, pr: watch.PrKey) ![]u8 {
        try validatePr(pr);
        try validatePage(self.page);
        const number = std.math.cast(i32, pr.number) orelse return error.InvalidTarget;
        if ((self.page == 1) != (self.after == null)) return error.InvalidCursor;
        if (self.after) |cursor| {
            if (cursor.len == 0 or cursor.len > max_cursor_bytes) return error.InvalidCursor;
            for (cursor) |c| if (c <= ' ' or c >= 127) return error.InvalidCursor;
        }
        return std.json.Stringify.valueAlloc(allocator, .{
            .query = rollup_query,
            .variables = .{ .owner = pr.owner, .repo = pr.repo, .number = number, .first = watch.observation_page_size, .after = self.after },
        }, .{});
    }
};

const test_pr: watch.PrKey = .{ .owner = "base", .repo = "repo", .number = 2736 };

test "PRW-ACTIONS-REQUEST fixed REST paths carry only bounded typed filters" {
    const a = std.testing.allocator;
    const Case = struct { request: Rest, expected: []const u8 };
    const cases: []const Case = &.{
        .{ .request = .{ .runs = .{ .head = @splat(0xab), .page = 2 } }, .expected = "/repos/base/repo/actions/runs?event=pull_request&head_sha=abababababababababababababababababababab&per_page=100&page=2" },
        .{ .request = .{ .exact_attempt = .{ .run = @fromBackingInt(@intCast(46859965472)), .number = @fromBackingInt(@intCast(2)) } }, .expected = "/repos/base/repo/actions/runs/46859965472/attempts/2" },
        .{ .request = .{ .candidates = .{ .source_owner = "fork", .source_ref = "feat/a&b%+#", .page = 10 } }, .expected = "/repos/base/repo/pulls?state=all&head=fork%3Afeat%2Fa%26b%25%2B%23&per_page=100&page=10" },
    };
    for (cases) |case| {
        const actual = try case.request.path(a, test_pr);
        defer a.free(actual);
        try std.testing.expectEqualStrings(case.expected, actual);
    }
    for (0..256) |page| {
        if (page >= 1 and page <= watch.observation_page_limit) continue;
        const runs: Rest = .{ .runs = .{ .head = @splat(0), .page = @intCast(page) } };
        const candidates: Rest = .{ .candidates = .{ .source_owner = "fork", .source_ref = "feat", .page = @intCast(page) } };
        try std.testing.expectError(error.InvalidPage, runs.path(a, test_pr));
        try std.testing.expectError(error.InvalidPage, candidates.path(a, test_pr));
    }
    const zero: Rest = .{ .exact_attempt = .{ .run = @fromBackingInt(@intCast(1)), .number = @fromBackingInt(@intCast(0)) } };
    try std.testing.expectError(error.InvalidAttempt, zero.path(a, test_pr));
    const invalid_owner: Rest = .{ .candidates = .{ .source_owner = "fork&state=open", .source_ref = "feat", .page = 1 } };
    try std.testing.expectError(error.InvalidTarget, invalid_owner.path(a, test_pr));
    const ambiguous_ref: Rest = .{ .candidates = .{ .source_owner = "fork", .source_ref = "x:y", .page = 1 } };
    try std.testing.expectError(error.InvalidRef, ambiguous_ref.path(a, test_pr));
}

test "PRW-ACTIONS-REQUEST rollup query is fixed and cursors are only variables" {
    const a = std.testing.allocator;
    for ([_]Rollup{ .{ .page = 1 }, .{ .page = 2, .after = "x\"}mutation{" } }) |request| {
        const json = try request.body(a, test_pr);
        defer a.free(json);
        const Payload = struct {
            query: []const u8,
            variables: struct { owner: []const u8, repo: []const u8, number: i32, first: i32, after: ?[]const u8 },
        };
        const payload = try std.json.parseFromSlice(Payload, a, json, .{});
        defer payload.deinit();
        try std.testing.expectEqualStrings(rollup_query, payload.value.query);
        try std.testing.expectEqualStrings("base", payload.value.variables.owner);
        try std.testing.expectEqualStrings("repo", payload.value.variables.repo);
        try std.testing.expectEqual(@as(i32, 2736), payload.value.variables.number);
        try std.testing.expectEqual(@as(i32, 100), payload.value.variables.first);
        if (request.after) |cursor| {
            try std.testing.expectEqualStrings(cursor, payload.value.variables.after.?);
        } else try std.testing.expect(payload.value.variables.after == null);
    }
    try std.testing.expectError(error.InvalidCursor, (Rollup{ .page = 1, .after = "cursor" }).body(a, test_pr));
    try std.testing.expectError(error.InvalidCursor, (Rollup{ .page = 2 }).body(a, test_pr));
    try std.testing.expectError(error.InvalidCursor, (Rollup{ .page = 2, .after = &(@as([max_cursor_bytes + 1]u8, @splat('x'))) }).body(a, test_pr));
    try std.testing.expectError(error.InvalidPage, (Rollup{ .page = 11, .after = "cursor" }).body(a, test_pr));
    try std.testing.expectError(error.InvalidTarget, (Rollup{ .page = 1 }).body(a, .{ .owner = "base", .repo = "repo", .number = @as(u64, std.math.maxInt(i32)) + 1 }));
}
