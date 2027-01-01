const std = @import("std");
const http = @import("http");
const Reply = @import("github_reply.zig").Reply;
const watch = @import("github_pr_watch.zig");
const descriptor = @import("github_pr_watch_descriptor.zig");
const secrets = @import("secret_value.zig");
const pages = @import("os/pages.zig");
const capture = @import("process_capture.zig");

pub const Cancel = *const std.atomic.Value(bool);
pub const Deadline = std.Io.Clock.Timestamp;
const max_helper_output = 64 * 1024;
const max_token = 4096;
pub const Response = @import("github_response.zig");
const Cache = @import("github_rest_cache.zig");
pub const max_body = Response.max_body;
pub const max_accounts = 100;
pub const max_login_bytes = descriptor.max_login_bytes;

pub fn check(io: std.Io, deadline: Deadline, cancel: Cancel) !void {
    if (cancel.load(.acquire)) return error.Cancelled;
    if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.Timeout;
}

fn environment(allocator: std.mem.Allocator, source: *const std.process.Environ.Map) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(allocator);
    errdefer env.deinit();
    for ([_][]const u8{ "PATH", "HOME", "GH_CONFIG_DIR", "XDG_CONFIG_HOME", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy", "SSL_CERT_FILE", "SSL_CERT_DIR" }) |key| {
        if (source.get(key)) |value| try env.put(key, value);
    }
    try env.put("GH_PROMPT_DISABLED", "1");
    try env.put("GH_NO_UPDATE_NOTIFIER", "1");
    return env;
}

fn helper(io: std.Io, env: *const std.process.Environ.Map, argv: []const []const u8, output: []u8, deadline: Deadline, cancel: Cancel) !usize {
    return capture.helper(io, env, argv, output, deadline, cancel, .{}) catch |err| return captureFailure(err);
}

fn helperWithClock(io: std.Io, env: *const std.process.Environ.Map, argv: []const []const u8, output: []u8, deadline: Deadline, cancel: Cancel, clock: anytype) !usize {
    return capture.helperWithClock(io, env, argv, output, deadline, cancel, clock, .{}) catch |err| return captureFailure(err);
}

fn captureFailure(err: anyerror) anyerror {
    return switch (err) {
        error.SpawnFailed => error.GhUnavailable,
        error.ProcessFailed => error.GhFailed,
        else => err,
    };
}

pub const Accounts = struct {
    names: [][]u8,
    pub fn deinit(self: *Accounts, allocator: std.mem.Allocator) void {
        for (self.names) |name| allocator.free(name);
        allocator.free(self.names);
        self.* = undefined;
    }
};

pub fn discover(allocator: std.mem.Allocator, io: std.Io, source: *const std.process.Environ.Map, deadline: Deadline, cancel: Cancel, gh: []const u8) !Accounts {
    var env = try environment(allocator, source);
    defer env.deinit();
    const bytes = try allocator.alloc(u8, max_helper_output);
    defer {
        secrets.wipeAndFree(allocator, bytes, .fromByteUnits(@alignOf(u8)), @returnAddress());
    }
    const used = try helper(io, &env, &.{ gh, "auth", "status", "--hostname", "github.com", "--json", "hosts", "--no-refresh" }, bytes, deadline, cancel);
    return parseAccounts(allocator, bytes[0..used]);
}

fn parseAccounts(allocator: std.mem.Allocator, input: []const u8) !Accounts {
    var wiping: secrets.WipingAllocator = .{ .backing = allocator };
    var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), input, .{}) catch return error.AccountDiscoveryFailed;
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return error.AccountDiscoveryFailed;
    const hosts = root.object.get("hosts") orelse return error.AccountDiscoveryFailed;
    if (hosts != .object) return error.AccountDiscoveryFailed;
    const entries = hosts.object.get("github.com") orelse return .{ .names = try allocator.alloc([]u8, 0) };
    if (entries != .array) return error.AccountDiscoveryFailed;
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    for (entries.array.items) |entry| {
        if (entry != .object) return error.AccountDiscoveryFailed;
        const login = entry.object.get("login") orelse return error.AccountDiscoveryFailed;
        const state = entry.object.get("state") orelse return error.AccountDiscoveryFailed;
        if (login != .string or state != .string) return error.AccountDiscoveryFailed;
        if (!descriptor.validLogin(login.string) or !std.mem.eql(u8, state.string, "success")) continue;
        var duplicate = false;
        for (names.items) |name| if (std.ascii.eqlIgnoreCase(name, login.string)) {
            duplicate = true;
            break;
        };
        if (!duplicate) {
            if (names.items.len >= max_accounts) return error.AccountDiscoveryFailed;
            const name = try allocator.dupe(u8, login.string);
            errdefer allocator.free(name);
            try names.append(allocator, name);
        }
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    return .{ .names = try names.toOwnedSlice(allocator) };
}

pub const Secret = struct {
    bytes: []u8,
    pub fn deinit(self: *Secret, allocator: std.mem.Allocator) void {
        secrets.wipeAndFree(allocator, self.bytes, .fromByteUnits(@alignOf(u8)), @returnAddress());
        self.* = undefined;
    }
};

pub fn token(allocator: std.mem.Allocator, io: std.Io, source: *const std.process.Environ.Map, login: []const u8, deadline: Deadline, cancel: Cancel, gh: []const u8) !Secret {
    if (!descriptor.validLogin(login)) return error.InvalidAccount;
    var env = try environment(allocator, source);
    defer env.deinit();
    var output: [max_token + 2]u8 = undefined;
    defer std.crypto.secureZero(u8, &output);
    const used = try helper(io, &env, &.{ gh, "auth", "token", "--hostname", "github.com", "--user", login, "--no-refresh" }, &output, deadline, cancel);
    const value = std.mem.trimEnd(u8, output[0..used], "\r\n");
    if (value.len == 0 or value.len > max_token) return error.InvalidToken;
    for (value) |c| if (c <= 32 or c >= 127) return error.InvalidToken;
    return .{ .bytes = try allocator.dupe(u8, value) };
}

fn resourcePath(path: []const u8) ![]const u8 {
    if (path.len > 4096 or !std.mem.startsWith(u8, path, "/repos/")) return error.InvalidTarget;
    for (path) |c| if (c <= ' ' or c >= 127 or c == '#' or c == '\\') return error.InvalidTarget;
    const end = std.mem.indexOfScalar(u8, path, '?') orelse path.len;
    var parts = std.mem.splitScalar(u8, path["/repos/".len..end], '/');
    var count: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or std.mem.indexOfScalar(u8, part, ':') != null) return error.InvalidTarget;
        count += 1;
    }
    if (count < 2) return error.InvalidTarget;
    return path;
}

test "GitHub resource reads stay within the fixed API origin" {
    var buf: Endpoint.PathBuffer = undefined;
    const valid = "/repos/org/repo/branches/a%2Fb?page=2";
    const long: [4096]u8 = @splat('b');
    try std.testing.expectEqualStrings(valid, try (Endpoint{ .resource = valid }).path(&buf));
    for ([_][]const u8{ "//other/repos/a/b", "https://other/repos/a/b", "/repos/a/b#frag", "/repos/a/b\r\n", "/repos/a/b\\c", "/repos/a/b/../c", "/repos/a//b", "/repos/a/b/https://other", "/repos/a", "/repos/a/" ++ long }) |bad| {
        try std.testing.expectError(error.InvalidTarget, (Endpoint{ .resource = bad }).path(&buf));
    }
}

pub const Endpoint = union(enum) {
    identity,
    pr: watch.PrKey,
    reviews: struct { pr: watch.PrKey, page: u8 },
    check_runs: struct { pr: watch.PrKey, head: watch.Digest, page: u8 },
    status: struct { pr: watch.PrKey, head: watch.Digest, page: u8 },

    resource: []const u8,

    pub const PathBuffer = [256]u8;

    pub fn path(endpoint: Endpoint, buffer: *PathBuffer) ![]const u8 {
        const pr: watch.PrKey, const page: ?u8 = switch (endpoint) {
            .identity => return "/user",
            .resource => |path_value| return resourcePath(path_value),
            .pr => |p| .{ p, null },
            inline .reviews, .check_runs, .status => |v| .{ v.pr, v.page },
        };
        try workflow_requests.validatePr(pr);
        if (page) |number| try watch.validatePage(number);
        return switch (endpoint) {
            .identity, .resource => unreachable,
            .pr => std.fmt.bufPrint(buffer, "/repos/{s}/{s}/pulls/{d}", .{ pr.owner, pr.repo, pr.number }),
            .reviews => |v| std.fmt.bufPrint(buffer, "/repos/{s}/{s}/pulls/{d}/reviews?per_page={d}&page={d}", .{ pr.owner, pr.repo, pr.number, watch.observation_page_size, v.page }),
            .check_runs => |v| std.fmt.bufPrint(buffer, "/repos/{s}/{s}/commits/{s}/check-runs?per_page={d}&page={d}&filter=all", .{ pr.owner, pr.repo, std.fmt.bytesToHex(v.head, .lower), watch.observation_page_size, v.page }),
            .status => |v| std.fmt.bufPrint(buffer, "/repos/{s}/{s}/commits/{s}/status?per_page={d}&page={d}", .{ pr.owner, pr.repo, std.fmt.bytesToHex(v.head, .lower), watch.observation_page_size, v.page }),
        };
    }
};

const merge_queue_query =
    \\query PullRequestMergeQueue($owner: String!, $repo: String!, $number: Int!) {
    \\  repository(owner: $owner, name: $repo) {
    \\    pullRequest(number: $number) {
    \\      headRefOid
    \\      baseRefOid
    \\      baseRefName
    \\      mergeQueueEntry { id state }
    \\    }
    \\  }
    \\}
;

fn mergeQueueBody(allocator: std.mem.Allocator, pr: watch.PrKey) ![]u8 {
    const number = std.math.cast(i32, pr.number) orelse return error.InvalidTarget;
    try workflow_requests.validatePr(pr);
    return std.json.Stringify.valueAlloc(allocator, .{
        .query = merge_queue_query,
        .variables = .{ .owner = pr.owner, .repo = pr.repo, .number = number },
    }, .{});
}

const Receiver = struct {
    allocator: std.mem.Allocator,
    response: *Response,
    location: ?[]u8 = null,
    failed: bool = false,
    pub fn observe(self: *Receiver, _: *http.Stream, event: http.Event) http.Verdict {
        switch (event) {
            .head => |head| if (head.kind == .final) {
                self.response.status = head.status;
                for (head.fields) |field| {
                    const slot = if (std.ascii.eqlIgnoreCase(field.name, "location"))
                        &self.location
                    else if (std.ascii.eqlIgnoreCase(field.name, "etag"))
                        &self.response.etag
                    else if (std.ascii.eqlIgnoreCase(field.name, "link"))
                        &self.response.link
                    else if (std.ascii.eqlIgnoreCase(field.name, "retry-after"))
                        &self.response.retry_after
                    else if (std.ascii.eqlIgnoreCase(field.name, "x-ratelimit-remaining"))
                        &self.response.rate_remaining
                    else if (std.ascii.eqlIgnoreCase(field.name, "x-ratelimit-reset"))
                        &self.response.rate_reset
                    else
                        continue;
                    if (slot.* != null or field.value.len > 8192) {
                        self.failed = true;
                        return .refuse;
                    }
                    slot.* = self.allocator.dupe(u8, field.value) catch {
                        self.failed = true;
                        return .refuse;
                    };
                }
            },
            else => {},
        }
        return .accept;
    }
};

const github_origin = "https://api.github.com";

pub fn get(allocator: std.mem.Allocator, io: std.Io, secret: *const Secret, endpoint: Endpoint, fetch: ?*Cache.Fetch, deadline: Deadline, cancel: Cancel) !Response {
    return getAt(allocator, io, secret, endpoint, fetch, deadline, cancel, github_origin, http.proxyFromEnvironment());
}

pub const getForTest = if (@import("builtin").is_test or @import("build_options").test_pauses) getLoopback else {};

fn getLoopback(allocator: std.mem.Allocator, io: std.Io, secret: *const Secret, endpoint: Endpoint, fetch: ?*Cache.Fetch, deadline: Deadline, cancel: Cancel, origin: []const u8) !Response {
    try @import("github_watch_origin.zig").validateLoopback(origin);
    return getAt(allocator, io, secret, endpoint, fetch, deadline, cancel, origin, null);
}

fn getAt(allocator: std.mem.Allocator, io: std.Io, secret: *const Secret, endpoint: Endpoint, fetch: ?*Cache.Fetch, deadline: Deadline, cancel: Cancel, origin: []const u8, proxy: ?http.Proxy) !Response {
    try check(io, deadline, cancel);
    var buffer: Endpoint.PathBuffer = undefined;
    const suffix = try endpoint.path(&buffer);
    return send(allocator, io, secret, origin, suffix, .{ .get = fetch }, deadline, cancel, proxy);
}

const ReviewThreads = struct {
    pr: watch.PrKey,
    cursor: ?[]const u8,

    fn body(self: ReviewThreads, allocator: std.mem.Allocator) ![]u8 {
        try workflow_requests.validatePr(self.pr);
        const number = std.math.cast(i32, self.pr.number) orelse return error.InvalidTarget;
        if (self.cursor) |cursor| if (cursor.len == 0 or cursor.len > 1024) return error.InvalidCursor;
        const query =
            \\query ReviewThreads($owner:String!, $repo:String!, $number:Int!, $cursor:String) {
            \\  repository(owner:$owner, name:$repo) {
            \\    pullRequest(number:$number) {
            \\      reviewThreads(first:100, after:$cursor) {
            \\        pageInfo { hasNextPage endCursor }
            \\        nodes { id isResolved comments(first:1) { nodes { databaseId } } }
            \\      }
            \\    }
            \\  }
            \\}
        ;
        return std.json.Stringify.valueAlloc(allocator, .{
            .query = query,
            .variables = .{ .owner = self.pr.owner, .repo = self.pr.repo, .number = number, .cursor = self.cursor },
        }, .{});
    }
};

test "GitHub review thread pages send cursors as variables" {
    const a = std.testing.allocator;
    var request: ReviewThreads = .{ .pr = .{ .owner = "org", .repo = "repo", .number = 3 }, .cursor = "test\"cursor" };
    const bytes = try request.body(a);
    defer a.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings(request.cursor.?, root.get("variables").?.object.get("cursor").?.string);
    try std.testing.expect(std.mem.indexOf(u8, root.get("query").?.string, "reviewThreads(first:100, after:$cursor)") != null);
    request.cursor = "";
    try std.testing.expectError(error.InvalidCursor, request.body(a));
}

const Forum = union(enum) {
    state: Coordinates,
    comments: struct { discussion: Coordinates, after: ?[]const u8 },
    replies: struct { id: []const u8, after: []const u8 },

    const Coordinates = struct { owner: []const u8, repo: []const u8, number: u31 };
    const discussion = "($owner:String!, $repo:String!, $number:Int!";
    const root = ") { repository(owner:$owner, name:$repo) { discussion(number:$number) { id number url ";
    const page = "totalCount pageInfo { hasNextPage endCursor } nodes { id databaseId url body author { login } ";
    const replies_page = page ++ "replyTo { databaseId } }";

    fn body(self: Forum, allocator: std.mem.Allocator) ![]u8 {
        return switch (self) {
            .state => |key| std.json.Stringify.valueAlloc(allocator, .{
                .query = "query DiscussionState" ++ discussion ++ root ++ "closed locked title body category { name } answer { url } } } }",
                .variables = key,
            }, .{}),
            .comments => |request| std.json.Stringify.valueAlloc(allocator, .{
                .query = "query DiscussionComments" ++ discussion ++ ", $after:String" ++ root ++
                    "comments(first:25, after:$after) { " ++ page ++ "replies(first:3) { " ++ replies_page ++ " } } } } } }",
                .variables = .{ .owner = request.discussion.owner, .repo = request.discussion.repo, .number = request.discussion.number, .after = request.after },
            }, .{}),
            .replies => |request| std.json.Stringify.valueAlloc(allocator, .{
                .query = "query DiscussionReplies($id:ID!, $after:String!) { node(id:$id) { ... on DiscussionComment { id databaseId discussion { id } replies(first:25, after:$after) { " ++ replies_page ++ " } } } }",
                .variables = request,
            }, .{}),
        };
    }
};

pub const GraphqlRequest = union(enum) {
    forum: Forum,
    review_threads: ReviewThreads,
    merge_queue: watch.PrKey,
    workflow_rollup: struct { pr: watch.PrKey, rollup: workflow_requests.Rollup },
};

pub fn readGraphql(allocator: std.mem.Allocator, io: std.Io, secret: *const Secret, request: GraphqlRequest, deadline: Deadline, cancel: Cancel) !Response {
    return readGraphqlAt(allocator, io, secret, request, deadline, cancel, github_origin, http.proxyFromEnvironment());
}

pub const readGraphqlForTest = if (@import("builtin").is_test or @import("build_options").test_pauses) readGraphqlLoopback else {};

fn readGraphqlLoopback(allocator: std.mem.Allocator, io: std.Io, secret: *const Secret, request: GraphqlRequest, deadline: Deadline, cancel: Cancel, origin: []const u8) !Response {
    try @import("github_watch_origin.zig").validateLoopback(origin);
    return readGraphqlAt(allocator, io, secret, request, deadline, cancel, origin, null);
}

fn readGraphqlAt(allocator: std.mem.Allocator, io: std.Io, secret: *const Secret, request: GraphqlRequest, deadline: Deadline, cancel: Cancel, origin: []const u8, proxy: ?http.Proxy) !Response {
    try check(io, deadline, cancel);
    const body = switch (request) {
        .review_threads => |query| try query.body(allocator),
        .forum => |query| try query.body(allocator),
        .merge_queue => |pr| try mergeQueueBody(allocator, pr),
        .workflow_rollup => |query| try query.rollup.body(allocator, query.pr),
    };
    defer secrets.wipeAndFree(allocator, body, .fromByteUnits(1), @returnAddress());
    if ((request == .workflow_rollup or request == .review_threads or request == .forum) and secret.bytes.len != 0 and std.mem.indexOf(u8, body, secret.bytes) != null) return error.InvalidResponse;
    return send(allocator, io, secret, origin, "/graphql", .{ .graphql = body }, deadline, cancel, proxy);
}

pub const readMergeQueueForTest = if (@import("builtin").is_test or @import("build_options").test_pauses) readMergeQueueLoopback else {};

fn readMergeQueueLoopback(allocator: std.mem.Allocator, io: std.Io, secret: *const Secret, pr: watch.PrKey, deadline: Deadline, cancel: Cancel, origin: []const u8) !Response {
    return readGraphqlLoopback(allocator, io, secret, .{ .merge_queue = pr }, deadline, cancel, origin);
}

const workflow_requests = @import("github_workflow_requests.zig");

pub fn readWorkflow(allocator: std.mem.Allocator, io: std.Io, secret: *const Secret, pr: watch.PrKey, read: workflow_requests.Rest, deadline: Deadline, cancel: Cancel) !Response {
    return readWorkflowAt(allocator, io, secret, pr, read, deadline, cancel, github_origin, http.proxyFromEnvironment());
}

pub const readWorkflowForTest = if (@import("builtin").is_test or @import("build_options").test_pauses) readWorkflowLoopback else {};
fn readWorkflowLoopback(allocator: std.mem.Allocator, io: std.Io, secret: *const Secret, pr: watch.PrKey, read: workflow_requests.Rest, deadline: Deadline, cancel: Cancel, origin: []const u8) !Response {
    try @import("github_watch_origin.zig").validateLoopback(origin);
    return readWorkflowAt(allocator, io, secret, pr, read, deadline, cancel, origin, null);
}

fn readWorkflowAt(allocator: std.mem.Allocator, io: std.Io, secret: *const Secret, pr: watch.PrKey, read: workflow_requests.Rest, deadline: Deadline, cancel: Cancel, origin: []const u8, proxy: ?http.Proxy) !Response {
    try check(io, deadline, cancel);
    const payload = try read.path(allocator, pr);
    defer secrets.wipeAndFree(allocator, payload, .fromByteUnits(1), @returnAddress());
    if (secret.bytes.len != 0 and std.mem.indexOf(u8, payload, secret.bytes) != null) return error.InvalidResponse;
    return send(allocator, io, secret, origin, payload, .{ .get = null }, deadline, cancel, proxy);
}

const Request = union(enum) {
    get: ?[]const u8,
    graphql: []const u8,

    const max_validator_bytes = 8192;

    const Plan = struct {
        method: http.Method,
        fields: [5]http.Field,
        count: usize,
        body: []const u8,

        fn sent(self: *const Plan) []const http.Field {
            return self.fields[0..self.count];
        }
    };

    fn plan(self: Request, auth: []const u8) error{InvalidValidator}!Plan {
        var result: Plan = .{ .method = .get, .fields = undefined, .count = 4, .body = "" };
        result.fields[0] = .{ .name = "authorization", .value = auth, .sensitive = true };
        result.fields[1] = .{ .name = "accept", .value = "application/vnd.github+json" };
        result.fields[2] = .{ .name = "user-agent", .value = "rui-pr-watcher" };
        result.fields[3] = .{ .name = "x-github-api-version", .value = "2022-11-28" };
        switch (self) {
            .get => |etag| if (etag) |value| {
                if (value.len > max_validator_bytes) return error.InvalidValidator;
                for (value) |c| if (c < 32 or c == 127) return error.InvalidValidator;
                result.fields[4] = .{ .name = "if-none-match", .value = value };
                result.count = 5;
            },
            .graphql => |body| {
                result.method = .post;
                result.body = body;
                result.fields[4] = .{ .name = "content-type", .value = "application/json" };
                result.count = 5;
            },
        }
        return result;
    }
};

test "a GitHub request sends its fixed fields, a GET its validator only when it is short printable text, and a GraphQL read posts its body as JSON" {
    const Row = struct { request: Request, method: http.Method, extra: ?http.Field, body: []const u8 };
    const long: [Request.max_validator_bytes]u8 = @splat('a');
    const rows = [_]Row{
        .{ .request = .{ .get = null }, .method = .get, .extra = null, .body = "" },
        .{ .request = .{ .get = "\"v1\"" }, .method = .get, .extra = .{ .name = "if-none-match", .value = "\"v1\"" }, .body = "" },
        .{ .request = .{ .get = "W/\"x y~\"" }, .method = .get, .extra = .{ .name = "if-none-match", .value = "W/\"x y~\"" }, .body = "" },
        .{ .request = .{ .get = "" }, .method = .get, .extra = .{ .name = "if-none-match", .value = "" }, .body = "" },
        .{ .request = .{ .get = &long }, .method = .get, .extra = .{ .name = "if-none-match", .value = &long }, .body = "" },
        .{ .request = .{ .graphql = "{\"query\":\"q\"}" }, .method = .post, .extra = .{ .name = "content-type", .value = "application/json" }, .body = "{\"query\":\"q\"}" },
        .{ .request = .{ .graphql = "" }, .method = .post, .extra = .{ .name = "content-type", .value = "application/json" }, .body = "" },
    };
    for (&rows) |*row| {
        const planned = try row.request.plan("Bearer t");
        const sent = planned.sent();
        try std.testing.expectEqual(row.method, planned.method);
        try std.testing.expectEqualStrings(row.body, planned.body);
        try std.testing.expectEqual(@as(usize, if (row.extra == null) 4 else 5), sent.len);
        try std.testing.expectEqualStrings("authorization", sent[0].name);
        try std.testing.expectEqualStrings("Bearer t", sent[0].value);
        try std.testing.expect(sent[0].sensitive);
        try std.testing.expectEqualStrings("application/vnd.github+json", sent[1].value);
        try std.testing.expectEqualStrings("rui-pr-watcher", sent[2].value);
        try std.testing.expectEqualStrings("2022-11-28", sent[3].value);
        for (sent[1..]) |field| try std.testing.expect(!field.sensitive);
        if (row.extra) |extra| {
            try std.testing.expectEqualStrings(extra.name, sent[4].name);
            try std.testing.expectEqualStrings(extra.value, sent[4].value);
        }
    }
    const too_long: [Request.max_validator_bytes + 1]u8 = @splat('a');
    for ([_][]const u8{ &too_long, "\"v\x00\"", "\"v\x1f\"", "\"v\x7f\"", "\"v\n\"", "\t" }) |refused| {
        try std.testing.expectError(error.InvalidValidator, (Request{ .get = refused }).plan("Bearer t"));
    }
}

const Read = union(enum) {
    get: ?*Cache.Fetch,
    graphql: []const u8,

    fn request(self: Read) Request {
        return switch (self) {
            .get => |fetch| .{ .get = if (fetch) |f| f.validator() else null },
            .graphql => |body| .{ .graphql = body },
        };
    }
};

fn send(allocator: std.mem.Allocator, io: std.Io, secret: *const Secret, origin: []const u8, suffix: []const u8, read: Read, deadline: Deadline, cancel: Cancel, proxy: ?http.Proxy) !Response {
    const auth = try std.fmt.allocPrint(allocator, "Bearer {s}", .{secret.bytes});
    defer {
        secrets.wipeAndFree(allocator, auth, .fromByteUnits(@alignOf(u8)), @returnAddress());
    }
    const body = pages.mapZeroed(u8, max_body) catch return error.OutOfMemory;
    defer pages.unmapZeroed(body);
    var client: http.Client = undefined;
    try client.init(allocator, io, .{ .stream_capacity = 1, .inactivity_ns = 30 * std.time.ns_per_s, .connect_timeout_ns = 10 * std.time.ns_per_s, .proxy = proxy });
    defer client.deinit();
    var path = suffix;
    var next: Reply.PathBuffer = undefined;
    var hops: usize = 0;
    while (true) : (hops += 1) {
        try check(io, deadline, cancel);
        var buffer: [http.max_url_bytes]u8 = undefined;
        const url = std.fmt.bufPrint(&buffer, "{s}{s}", .{ origin, path }) catch return error.InvalidUrl;
        var response: Response = .{ .status = 0, .body = &.{} };
        errdefer response.deinit(allocator);
        var receiver: Receiver = .{ .allocator = allocator, .response = &response };
        defer if (receiver.location) |value| secrets.wipeAndFree(allocator, value, .fromByteUnits(1), @returnAddress());
        const planned = try read.request().plan(auth);
        try exchange(&client, try client.addEndpoint(url), &planned, body, &receiver, io, deadline, cancel);
        if (read == .get) {
            const reply = response.reply();
            if (reply.isRedirect() and reply.exhausted()) return response;
            if (try reply.redirect(url, receiver.location, hops, &next)) |redirect| {
                if (@import("github_observation.zig").reflects(secret.bytes, &.{redirect})) return error.InvalidResponse;
                if (read.get) |fetch| fetch.follow(redirect);
                path = redirect;
                response.deinit(allocator);
                continue;
            }
        }
        return response;
    }
}

fn exchange(client: *http.Client, target: http.Endpoint, planned: *const Request.Plan, body: []u8, receiver: *Receiver, io: std.Io, deadline: Deadline, cancel: Cancel) !void {
    var stream: http.Stream = .idle;
    try client.prepare(&stream, .{
        .endpoint = target,
        .method = planned.method,
        .fields = planned.sent(),
        .body = .{ .bytes = planned.body },
        .sink = .{ .buffer = body },
    });
    defer {
        client.cancel(&stream);
        std.crypto.secureZero(u8, body[0..@intCast(stream.responseLength())]);
        stream.deinit();
    }
    client.launch(&stream);
    while (true) {
        try check(io, deadline, cancel);
        try client.drive(receiver);
        if (client.nextFinished()) |_| {
            if (receiver.failed or stream.end().?.cause != .complete or receiver.response.status == 0) return error.RequestFailed;
            if (planned.method == .get and receiver.response.reply().isRedirect()) return;
            receiver.response.body = try receiver.allocator.dupe(u8, body[0..@intCast(stream.responseLength())]);
            return;
        }
        try client.waitForProgress(deadline, cancel.load(.acquire), .down);
    }
}

test "PRW-9 paths are fixed and reject unvalidated targets" {
    var buffer: Endpoint.PathBuffer = undefined;
    const pr: watch.PrKey = .{ .owner = "org", .repo = "repo", .number = 42 };
    const target = try (Endpoint{ .reviews = .{ .pr = pr, .page = 2 } }).path(&buffer);
    try std.testing.expectEqualStrings("/repos/org/repo/pulls/42/reviews?per_page=100&page=2", target);
    try std.testing.expectError(error.InvalidTarget, (Endpoint{ .pr = .{ .owner = "org/other", .repo = "repo", .number = 1 } }).path(&buffer));
    for ([_]u8{ 0, 11, 255 }) |page| {
        try std.testing.expectError(error.InvalidPage, (Endpoint{ .reviews = .{ .pr = pr, .page = page } }).path(&buffer));
        try std.testing.expectError(error.InvalidPage, (Endpoint{ .check_runs = .{ .pr = pr, .head = @splat(0xab), .page = page } }).path(&buffer));
        try std.testing.expectError(error.InvalidPage, (Endpoint{ .status = .{ .pr = pr, .head = @splat(0xab), .page = page } }).path(&buffer));
    }
    const status_path = try (Endpoint{ .status = .{ .pr = pr, .head = @splat(0xab), .page = 1 } }).path(&buffer);
    try std.testing.expectEqualStrings("/repos/org/repo/commits/abababababababababababababababababababab/status?per_page=100&page=1", status_path);
    const checks_path = try (Endpoint{ .check_runs = .{ .pr = pr, .head = @splat(0xab), .page = 2 } }).path(&buffer);
    try std.testing.expectEqualStrings("/repos/org/repo/commits/abababababababababababababababababababab/check-runs?per_page=100&page=2&filter=all", checks_path);
}

test "PRW-211 merge queue read posts a fixed query with validated PR variables" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const Peer = http.testing.Peer;
    const Fixture = struct {
        const reply = "{\"data\":{\"repository\":{\"pullRequest\":{\"headRefOid\":\"abcd\",\"baseRefOid\":\"ef01\",\"baseRefName\":\"main\",\"mergeQueueEntry\":null}}}}";

        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            peer.respond(stream, 200, reply);
        }

        fn read(credential: *const Secret, pr: watch.PrKey, deadline: Deadline, cancel: Cancel, origin: []const u8, done: *std.atomic.Value(bool)) anyerror!Response {
            defer done.store(true, .release);
            return readMergeQueueForTest(std.testing.allocator, std.testing.io, credential, pr, deadline, cancel, origin);
        }

        const Pump = struct {
            peer: *Peer,
            done: *const std.atomic.Value(bool),

            fn step(self: @This()) !bool {
                try self.peer.pump();
                return self.done.load(.acquire);
            }
        };
    };
    const peer = try Peer.start(a, .{ .on_request = Fixture.respond });
    defer peer.stop();
    const origin = peer.url()[0 .. peer.url().len - "/v1/responses".len];
    const secret: Secret = .{ .bytes = @constCast("synthetic") };
    var stopped: std.atomic.Value(bool) = .init(false);
    const deadline: Deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
    for ([_]watch.PrKey{
        .{ .owner = "org/other", .repo = "repo", .number = 1 },
        .{ .owner = "org", .repo = "..", .number = 1 },
        .{ .owner = "org", .repo = "repo", .number = 0 },
        .{ .owner = "org", .repo = "repo", .number = @as(u64, std.math.maxInt(i32)) + 1 },
    }) |pr| try std.testing.expectError(error.InvalidTarget, readMergeQueueForTest(a, io, &secret, pr, deadline, &stopped, origin));
    const pr: watch.PrKey = .{ .owner = "org", .repo = "repo", .number = std.math.maxInt(i32) };
    stopped.store(true, .release);
    try std.testing.expectError(error.Cancelled, readMergeQueueForTest(a, io, &secret, pr, deadline, &stopped, origin));
    stopped.store(false, .release);
    var done: std.atomic.Value(bool) = .init(false);
    var pending = try std.Io.concurrent(io, Fixture.read, .{ &secret, pr, deadline, &stopped, origin, &done });
    var joined = false;
    defer if (!joined) {
        stopped.store(true, .release);
        if (pending.cancel(io)) |result| {
            var response = result;
            response.deinit(a);
        } else |_| {}
    };
    try test_poll.waitUntil(io, deadline, Fixture.Pump{ .peer = peer, .done = &done }, Fixture.Pump.step);
    const result = pending.await(io);
    joined = true;
    var response = try result;
    defer response.deinit(a);
    try std.testing.expectEqual(@as(u16, 200), response.status);
    try std.testing.expectEqualStrings(Fixture.reply, response.body);
    try std.testing.expectEqual(@as(usize, 1), peer.streams.items.len);
    const observed = peer.streams.items[0];
    try std.testing.expectEqualStrings("POST", observed.method.items);
    try std.testing.expectEqualStrings("/graphql", observed.path.items);
    try std.testing.expectEqualStrings("Bearer synthetic", observed.authorization.items);
    const Payload = struct {
        query: []const u8,
        variables: struct { owner: []const u8, repo: []const u8, number: i32 },
    };
    const parsed = try std.json.parseFromSlice(Payload, a, observed.body.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(merge_queue_query, parsed.value.query);
    try std.testing.expectEqualStrings("org", parsed.value.variables.owner);
    try std.testing.expectEqualStrings("repo", parsed.value.variables.repo);
    try std.testing.expectEqual(std.math.maxInt(i32), parsed.value.variables.number);
}

test "PRW-8 gh discovery and exact account token use a scrubbed noninteractive environment" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(io, .{ .sub_path = "gh", .data =
        \\#!/bin/sh
        \\[ "${GH_PROMPT_DISABLED}" = 1 ] || exit 21
        \\[ -z "${GH_TOKEN+x}${GITHUB_TOKEN+x}${GH_ENTERPRISE_TOKEN+x}${GITHUB_ENTERPRISE_TOKEN+x}" ] || exit 22
        \\if [ "$1 $2 $3 $4 $5 $6 $7" = "auth status --hostname github.com --json hosts --no-refresh" ]; then
        \\  printf '%s\n' '{"hosts":{"github.com":[{"login":"alice","state":"success"}]}}'
        \\elif [ "$1 $2 $3 $4 $5 $6 $7" = "auth token --hostname github.com --user alice --no-refresh" ]; then
        \\  printf 'synthetic-token\n'
        \\else
        \\  exit 23
        \\fi
    , .flags = .{ .permissions = .fromMode(0o700) } });
    const fixture_path = try dir.dir.realPathFileAlloc(io, ".", a);
    defer a.free(fixture_path);
    const executable = try std.fmt.allocPrint(a, "{s}/gh", .{fixture_path});
    defer a.free(executable);
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try env.put("PATH", fixture_path);
    try env.put("HOME", fixture_path);
    inline for (.{ "GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN" }) |key| try env.put(key, "synthetic-ambient-secret");
    var stopped: std.atomic.Value(bool) = .init(false);
    const deadline: Deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
    var accounts = try discover(a, io, &env, deadline, &stopped, executable);
    defer accounts.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), accounts.names.len);
    try std.testing.expectEqualStrings("alice", accounts.names[0]);
    var credential = try token(a, io, &env, "alice", deadline, &stopped, executable);
    defer credential.deinit(a);
    try std.testing.expectEqualStrings("synthetic-token", credential.bytes);
    try std.testing.expectError(error.GhFailed, token(a, io, &env, "other", deadline, &stopped, executable));
    stopped.store(true, .release);
    try std.testing.expectError(error.Cancelled, discover(a, io, &env, deadline, &stopped, executable));
    stopped.store(false, .release);
    const expired: Deadline = .fromNow(io, .{ .raw = .fromMilliseconds(0), .clock = .awake });
    try std.testing.expectError(error.Timeout, token(a, io, &env, "alice", expired, &stopped, executable));
}

test "GitHub small replies leave less than one response limit in the caller arena" {
    const Peer = http.testing.Peer;
    const PollPeer = @import("github_subscription.zig").PollPeer;
    try PollPeer.exercise(struct {
        pub fn respond(peer: *Peer, stream: *Peer.Stream) void {
            if (std.mem.eql(u8, stream.path.items, "/user"))
                return peer.respondHeaders(stream, 302, "redirect body", &.{.{ .name = "location", .value = "/moved" }});
            peer.respond(stream, 200, "ok");
        }

        pub fn run(self: *PollPeer) anyerror!void {
            defer self.done.store(true, .release);
            var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer storage.deinit();
            const a = storage.allocator();
            var response = try self.client.get(a, .identity);
            defer response.deinit(a);
            try std.testing.expectEqualStrings("ok", response.body);
            try std.testing.expect(storage.queryCapacity() < max_body);
        }
    }, 2, null);
}

test "GitHub exchanges wipe only written bytes on success, redirect, failure and cancellation" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const Fixture = struct {
        threadlocal var peer: *http.testing.Peer = undefined;
        threadlocal var cancel: std.atomic.Value(bool) = .init(false);
        threadlocal var body: [12]u8 = undefined;
        threadlocal var cancel_after_body: bool = false;

        fn pump(client: *http.Client, _: u32) http.DriveError!void {
            if (cancel_after_body and std.mem.startsWith(u8, &body, "secret")) {
                cancel.store(true, .release);
                client.wake();
                return;
            }
            peer.pump() catch return error.PollFailed;
        }
    };
    http.test_access.before_wait = Fixture.pump;
    defer http.test_access.before_wait = null;
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecret";
    const moved = "HTTP/1.1 302 Found\r\nContent-Length: 6\r\n\r\nsecret";
    const Case = struct {
        reply: []const u8,
        want: anyerror![]const u8,
        request: Request = .{ .get = null },
        allocator: std.mem.Allocator = std.testing.allocator,
        written: usize = 6,
        cancel_after_body: bool = false,
    };
    for ([_]Case{
        .{ .reply = ok, .want = "secret" },
        .{ .reply = ok, .allocator = std.testing.failing_allocator, .want = error.OutOfMemory },
        .{ .reply = moved, .want = "" },
        .{ .reply = moved, .request = .{ .graphql = "{}" }, .want = "secret" },
        .{ .reply = "HTTP/1.1 304 Not Modified\r\n\r\n", .written = 0, .want = "" },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\nsecret", .want = error.RequestFailed },
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nsecret", .cancel_after_body = true, .want = error.Cancelled },
    }) |case| {
        Fixture.peer = try http.testing.Peer.start(a, .{ .http1_reply = case.reply });
        defer Fixture.peer.stop();
        Fixture.cancel.store(false, .release);
        Fixture.body = @splat(0xa5);
        Fixture.cancel_after_body = case.cancel_after_body;
        var client: http.Client = undefined;
        try client.init(a, io, .{ .stream_capacity = 1, .inactivity_ns = 5 * std.time.ns_per_s, .connect_timeout_ns = std.time.ns_per_s, .cleartext = .http1 });
        defer client.deinit();
        var response: Response = .{ .status = 0, .body = &.{} };
        defer response.deinit(case.allocator);
        var receiver: Receiver = .{ .allocator = case.allocator, .response = &response };
        const plan = try case.request.plan("Bearer synthetic");
        const deadline: Deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake });
        const result = exchange(&client, try client.addEndpoint(Fixture.peer.url()), &plan, &Fixture.body, &receiver, io, deadline, &Fixture.cancel);
        if (case.want) |want| {
            try result;
            try std.testing.expectEqualStrings(want, response.body);
        } else |err| try std.testing.expectError(err, result);
        try std.testing.expect(std.mem.allEqual(u8, Fixture.body[0..case.written], 0));
        try std.testing.expect(std.mem.allEqual(u8, Fixture.body[case.written..], 0xa5));
    }
}

fn checkPartialResponse(event: http.testing.PartialResponse.Event, expected: anyerror) !void {
    var partial: http.testing.PartialResponse = undefined;
    try partial.start(event, 200);
    defer partial.stop();
    const url = partial.peer.url();
    const origin = url[0 .. url.len - "/v1/responses".len];
    const secret: Secret = .{ .bytes = @constCast("synthetic") };
    const result = getForTest(std.testing.allocator, partial.io, &secret, .identity, null, partial.deadline, &partial.cancel, origin);
    try partial.expectWaitAfterHead(if (event == .shorten) 19 else null);
    try std.testing.expectError(expected, result);
}

test "GitHub cancels a partial response before another wait" {
    try checkPartialResponse(.cancel, error.Cancelled);
}

test "GitHub checks the deadline after a partial response" {
    try checkPartialResponse(.deadline, error.Timeout);
    try checkPartialResponse(.shorten, error.Timeout);
}

test "PRW-32 cancelled request never opens a connection" {
    var stopped: std.atomic.Value(bool) = .init(true);
    var secret: Secret = .{ .bytes = @constCast("synthetic") };
    const deadline: Deadline = .fromNow(std.testing.io, .{ .raw = .fromSeconds(1), .clock = .awake });
    try std.testing.expectError(error.Cancelled, get(std.testing.allocator, std.testing.io, &secret, .identity, null, deadline, &stopped));
}

const test_poll = @import("test_poll");

test "PRW-30 gh helper deadline covers a running child and a child that closes its pipes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const FakeClock = struct {
        expired: std.atomic.Value(bool) = .init(false),
        limit: i96,
        pub fn now(self: *const @This(), _: std.Io, _: std.Io.Clock) std.Io.Timestamp {
            return .{ .nanoseconds = if (self.expired.load(.acquire)) self.limit else self.limit - 1 };
        }
    };
    const Worker = struct {
        io: std.Io,
        env: *const std.process.Environ.Map,
        executable: []const u8,
        deadline: Deadline,
        clock: *const FakeClock,
        cancelled: *const std.atomic.Value(bool),
        failure: ?anyerror = null,
        done: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            var output: [32]u8 = undefined;
            _ = helperWithClock(self.io, self.env, &.{self.executable}, &output, self.deadline, self.cancelled, self.clock) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try env.put("HOME", root);
    for ([_][]const u8{
        "#!/bin/sh\ntrap '' TERM\necho \"$$\" > \"$HOME/ready.tmp\"\n/bin/mv \"$HOME/ready.tmp\" \"$HOME/ready\"\nexec /bin/sleep 300\n",
        "#!/bin/sh\ntrap '' TERM\nexec 1>&- 2>&-\necho \"$$\" > \"$HOME/ready.tmp\"\n/bin/mv \"$HOME/ready.tmp\" \"$HOME/ready\"\nexec /bin/sleep 300\n",
    }) |script| {
        try dir.dir.writeFile(io, .{ .sub_path = "gh", .data = script, .flags = .{ .permissions = .fromMode(0o700) } });
        const executable = try dir.dir.realPathFileAlloc(io, "gh", a);
        defer a.free(executable);
        const deadline: Deadline = .fromNow(io, .{ .raw = .fromSeconds(3600), .clock = .awake });
        var clock: FakeClock = .{ .limit = deadline.raw.nanoseconds };
        var cancelled: std.atomic.Value(bool) = .init(false);
        var worker: Worker = .{ .io = io, .env = &env, .executable = executable, .deadline = deadline, .clock = &clock, .cancelled = &cancelled };
        const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
        var joined = false;
        defer if (!joined) {
            cancelled.store(true, .release);
            thread.join();
        };
        const watchdog: Deadline = .fromNow(io, .{ .raw = .fromSeconds(15), .clock = .awake });
        const Ready = struct {
            dir: std.Io.Dir,
            io: std.Io,
            fn ready(self: @This()) bool {
                self.dir.access(self.io, "ready", .{}) catch return false;
                return true;
            }
        };
        test_poll.waitUntil(io, watchdog, Ready{ .dir = dir.dir, .io = io }, Ready.ready) catch return error.TestHelperNotReady;
        const text = try dir.dir.readFileAlloc(io, "ready", a, .limited(64));
        defer a.free(text);
        const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \r\n"), 10);
        try std.testing.expect(!worker.done.load(.acquire));
        clock.expired.store(true, .release);
        test_poll.waitUntil(io, watchdog, &worker.done, test_poll.isSet) catch return error.TestHelperDidNotStop;
        thread.join();
        joined = true;
        try std.testing.expectEqual(@as(?anyerror, error.Timeout), worker.failure);
        try std.testing.expectEqual(@as(c_int, -1), std.c.kill(pid, @fromBackingInt(@intCast(0))));
        try std.testing.expectEqual(std.posix.E.SRCH, std.posix.errno(-1));
        try dir.dir.deleteFile(io, "ready");
    }
}

test "PRW-82 response release frees only storage the response owns" {
    const a = std.testing.allocator;
    var empty: Response = .{ .status = 304, .body = try a.dupe(u8, ""), .etag = try a.dupe(u8, "\"v1\"") };
    empty.deinit(a);
    var owned: Response = .{ .status = 200, .body = try a.dupe(u8, "{}"), .link = try a.dupe(u8, "next") };
    owned.deinit(a);
    var bare: Response = .{ .status = 200, .body = try a.dupe(u8, "") };
    bare.deinit(a);
}
