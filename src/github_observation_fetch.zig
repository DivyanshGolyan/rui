const std = @import("std");
const watch = @import("github_pr_watch.zig");
const parse = @import("github_observation.zig");
const transport = @import("github_transport.zig");
const discussion = @import("github_discussion_fetch.zig");
const discussion_parse = @import("github_discussion.zig");
const discussion_request = @import("github_discussion_request.zig");
const pressure = @import("github_watch_pressure.zig");
const transport_policy = @import("transport_policy.zig");

const optional_rate_retry_seconds = 60;
const secrets = @import("secret_value.zig");

pub const DiscussionSchedule = discussion.Schedule;
pub const DiscussionWindow = enum { open_only, include_terminal };

const terminal_discussion_ms = 1300;

pub const Budget = struct { context: *anyopaque, acquire: *const fn (*anyopaque) bool };

pub const GraphqlBackoff = struct {
    retry_at: ?i64 = null,

    fn canRead(self: GraphqlBackoff, now: i64) bool {
        return now >= (self.retry_at orelse return true);
    }

    fn limited(self: *GraphqlBackoff, response: anytype, now: i64) void {
        var hint: ?i64 = null;
        optionalRateLimit(response, now, &hint);
        self.retry_at = hint;
    }
};

pub const Result = struct {
    observation: watch.Observation,
    checks: []watch.ObservedCheck,
    reviews: []watch.Review,
    discussion_poll: ?discussion.Poll = null,
    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        allocator.free(self.checks);
        allocator.free(self.reviews);
        if (self.discussion_poll) |poll| poll.deinit(allocator);
        self.* = undefined;
    }
};

fn json(wiping: *secrets.WipingAllocator, response: anytype) !std.json.Parsed(std.json.Value) {
    if (response.status != 200) return error.HttpFailure;
    return std.json.parseFromSlice(std.json.Value, wiping.allocator(), response.body, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidResponse,
    };
}

fn responseStatus(response: anytype, now: i64, retry_at: *?i64) !void {
    const limited = response.status == 429 or (response.status == 403 and (response.retry_after != null or exhausted(response)));
    if (limited) {
        rateLimitHint(response, now, retry_at);
        return error.RateLimited;
    }
    if (response.status == 401) return error.AuthenticationFailed;
    if (response.status == 403 or response.status == 404) return error.AccessDenied;
    if (response.status != 200) return error.HttpFailure;
}

fn rateLimitHint(response: anytype, now: i64, retry_at: *?i64) void {
    var when = now;
    if (response.retry_after) |header| {
        if (transport_policy.parseRetryAfter(header, now)) |constraint| {
            when = switch (constraint) {
                .delay_ms => |delay_ms| std.math.add(i64, now, @intCast(delay_ms / 1000)) catch std.math.maxInt(i64),
                .deadline_ms => |deadline_ms| @max(when, @divFloor(deadline_ms, 1000)),
            };
        } else if (header.len > 0) {
            var digits_only = true;
            for (header) |c| if (!std.ascii.isDigit(c)) {
                digits_only = false;
                break;
            };
            if (digits_only) when = std.math.maxInt(i64);
        }
    }
    if (response.rate_reset) |header| {
        if (std.fmt.parseInt(i64, header, 10)) |reset| {
            when = @max(when, reset);
        } else |_| {}
    }
    if (when > now) retry_at.* = @min(when, std.math.add(i64, now, watch.max_retry_seconds) catch std.math.maxInt(i64));
}

fn exhausted(response: anytype) bool {
    return if (response.rate_remaining) |remaining| std.mem.eql(u8, remaining, "0") else false;
}

fn optionalRateLimit(response: anytype, now: i64, retry_at: *?i64) void {
    rateLimitHint(response, now, retry_at);
    if (retry_at.* == null) retry_at.* = now +| optional_rate_retry_seconds;
}

/// Metadata set slices in the result borrow `metadata_sets` until the next fetch.
pub fn fetch(allocator: std.mem.Allocator, io: std.Io, secret: *const transport.Secret, login: []const u8, pr: watch.PrKey, observed_at: i64, deadline: transport.Deadline, cancel: transport.Cancel, cache: *pressure.Cache, budget: *const Budget, metadata_sets: *watch.MetadataSets, schedule: *DiscussionSchedule, discussion_window: DiscussionWindow, graphql_backoff: *GraphqlBackoff, retry_at: *?i64) !Result {
    retry_at.* = null;
    var backend: Backend = .{ .cache = cache, .budget = budget, .login = login, .schedule = schedule, .discussion_window = discussion_window };
    return fetchInternal(false, &backend, allocator, io, secret, login, pr, observed_at, deadline, cancel, "", metadata_sets, graphql_backoff, retry_at);
}

pub const fetchForTest = if (@import("builtin").is_test or @import("build_options").test_pauses) fetchLoopback else {};
fn fetchLoopback(allocator: std.mem.Allocator, io: std.Io, secret: *const transport.Secret, login: []const u8, pr: watch.PrKey, observed_at: i64, deadline: transport.Deadline, cancel: transport.Cancel, origin: []const u8, cache: *pressure.Cache, budget: *const Budget, metadata_sets: *watch.MetadataSets, schedule: *DiscussionSchedule, discussion_window: DiscussionWindow, graphql_backoff: *GraphqlBackoff, retry_at: *?i64) !Result {
    retry_at.* = null;
    var backend: Backend = .{ .cache = cache, .budget = budget, .login = login, .schedule = schedule, .discussion_window = discussion_window };
    return fetchInternal(true, &backend, allocator, io, secret, login, pr, observed_at, deadline, cancel, origin, metadata_sets, graphql_backoff, retry_at);
}

const Backend = struct {
    cache: *pressure.Cache,
    budget: *const Budget,
    login: []const u8,
    schedule: *DiscussionSchedule,
    discussion_window: DiscussionWindow,

    fn acquire(self: *Backend) bool {
        return self.budget.acquire(self.budget.context);
    }

    fn get(self: *Backend, comptime test_mode: bool, allocator: std.mem.Allocator, io: std.Io, secret: *const transport.Secret, endpoint: transport.Endpoint, deadline: transport.Deadline, cancel: transport.Cancel, origin: []const u8, scope: ?watch.Digest) !transport.Response {
        if (cancel.load(.acquire)) return error.Cancelled;
        if (!self.acquire()) return error.RequestBudgetExhausted;
        const cached = if (endpoint == .identity) null else self.cache.get(self.login, endpoint, scope);
        const validator: ?[]const u8 = if (cached) |entry| entry.etag else null;
        var response = if (comptime test_mode)
            try transport.getForTest(allocator, io, secret, endpoint, validator, deadline, cancel, origin)
        else
            try transport.get(allocator, io, secret, endpoint, validator, deadline, cancel);
        errdefer response.deinit(allocator);
        if (response.status == 304) {
            const entry = cached orelse return error.InvalidResponse;
            var copy = try pressure.clone(allocator, entry);
            std.mem.swap(?[]u8, &copy.rate_remaining, &response.rate_remaining);
            std.mem.swap(?[]u8, &copy.rate_reset, &response.rate_reset);
            std.mem.swap(?[]u8, &copy.retry_after, &response.retry_after);
            response.deinit(allocator);
            return copy;
        }
        if (response.status == 200 and endpoint != .identity) {
            const reflected = secret.bytes.len > 0 and (std.mem.indexOf(u8, response.body, secret.bytes) != null or
                (if (response.etag) |value| std.mem.indexOf(u8, value, secret.bytes) != null else false) or
                (if (response.link) |value| std.mem.indexOf(u8, value, secret.bytes) != null else false));
            if (reflected) {
                var uncached = response;
                uncached.etag = null;
                try self.cache.put(allocator, self.login, endpoint, scope, &uncached);
            } else try self.cache.put(allocator, self.login, endpoint, scope, &response);
        }
        return response;
    }

    fn readGraphql(_: *Backend, comptime test_mode: bool, allocator: std.mem.Allocator, io: std.Io, secret: *const transport.Secret, request: transport.GraphqlRequest, deadline: transport.Deadline, cancel: transport.Cancel, origin: []const u8) !transport.Response {
        if (comptime test_mode) return transport.readGraphqlForTest(allocator, io, secret, request, deadline, cancel, origin);
        return transport.readGraphql(allocator, io, secret, request, deadline, cancel);
    }
};

fn OptionalGraphql(comptime test_mode: bool, comptime BackendType: type) type {
    return struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        secret: *const transport.Secret,
        deadline: transport.Deadline,
        cancel: transport.Cancel,
        origin: []const u8,
        backend: BackendType,
        backoff: *GraphqlBackoff,
        wiping: *secrets.WipingAllocator,
        stopped: bool = false,

        fn read(self: *@This(), request: transport.GraphqlRequest) error{Cancelled}!?std.json.Parsed(std.json.Value) {
            transport.check(self.io, self.deadline, self.cancel) catch |err| switch (err) {
                error.Cancelled => return error.Cancelled,
                error.Timeout => return null,
            };
            const started: i64 = @intCast(std.Io.Clock.real.now(self.io).toSeconds());
            if (self.stopped or !self.backoff.canRead(started)) return null;
            if (!self.backend.acquire()) {
                self.stopped = true;
                return null;
            }

            // Request construction, transport and decoding can lose optional data,
            // including on allocation failure. The finished REST observation remains
            // valid. Null leaves the requested data unconfirmed; cancellation ends the poll.
            var response = self.backend.readGraphql(test_mode, self.allocator, self.io, self.secret, request, self.deadline, self.cancel, self.origin) catch |err| switch (err) {
                error.Cancelled => return error.Cancelled,
                else => return null,
            };
            defer response.deinit(self.allocator);
            const now: i64 = @intCast(std.Io.Clock.real.now(self.io).toSeconds());
            var hint: ?i64 = null;
            responseStatus(&response, now, &hint) catch |err| {
                if (err == error.RateLimited) self.backoff.limited(&response, now);
                if (err == error.AuthenticationFailed or err == error.AccessDenied) self.stopped = true;
                return null;
            };
            if (exhausted(&response)) self.backoff.limited(&response, now);
            const parsed = json(self.wiping, &response) catch return null;
            if (parse.graphqlRateLimited(parsed.value)) self.backoff.limited(&response, now);
            return parsed;
        }
    };
}

fn DiscussionReader(comptime Graphql: type) type {
    return struct {
        allocator: std.mem.Allocator,
        graphql: Graphql,
        head: watch.Digest,

        pub fn read(self: *@This(), request: discussion_request.Request) error{Cancelled}!?std.json.Parsed(std.json.Value) {
            var parsed = (try self.graphql.read(.{ .discussion = request })) orelse return null;
            if (request == .discussion and !discussion_parse.pullHeadMatches(parsed.value, self.head)) {
                parsed.deinit();
                return null;
            }
            return parsed;
        }
    };
}

fn fetchInternal(comptime test_mode: bool, backend: anytype, allocator: std.mem.Allocator, io: std.Io, secret: *const transport.Secret, login: []const u8, pr: watch.PrKey, observed_at: i64, deadline: transport.Deadline, cancel: transport.Cancel, origin: []const u8, metadata_sets: *watch.MetadataSets, graphql_backoff: *GraphqlBackoff, retry_at: *?i64) !Result {
    var wiping: secrets.WipingAllocator = .{ .backing = allocator };
    var identity_response = try backend.get(test_mode, allocator, io, secret, .identity, deadline, cancel, origin, null);
    defer identity_response.deinit(allocator);
    try responseStatus(&identity_response, @intCast(std.Io.Clock.real.now(io).toSeconds()), retry_at);
    var identity_json = try json(&wiping, &identity_response);
    defer identity_json.deinit();
    if (identity_json.value != .object) return error.IdentityMismatch;
    const actual = identity_json.value.object.get("login") orelse return error.IdentityMismatch;
    if (actual != .string or !std.ascii.eqlIgnoreCase(actual.string, login)) return error.IdentityMismatch;

    var first_response = try backend.get(test_mode, allocator, io, secret, .{ .pr = pr }, deadline, cancel, origin, null);
    defer first_response.deinit(allocator);
    try responseStatus(&first_response, @intCast(std.Io.Clock.real.now(io).toSeconds()), retry_at);
    var first_json = try json(&wiping, &first_response);
    defer first_json.deinit();
    const first = try parse.pull(first_json.value);
    const check_buffer = try allocator.alloc(watch.ObservedCheck, 2 * watch.observation_page_limit * watch.observation_page_size);
    errdefer allocator.free(check_buffer);
    const review_buffer = try allocator.alloc(watch.Review, watch.observation_page_limit * watch.observation_page_size);
    errdefer allocator.free(review_buffer);
    var checks: parse.Checks = .{ .items = check_buffer };
    var reviews: parse.Reviews = .{ .items = review_buffer };
    const runs_complete = try pages(test_mode, backend, allocator, io, secret, pr, first.head, deadline, cancel, origin, retry_at, .runs, &checks, &reviews);
    const statuses_complete = try pages(test_mode, backend, allocator, io, secret, pr, first.head, deadline, cancel, origin, retry_at, .statuses, &checks, &reviews);
    const reviews_complete = try pages(test_mode, backend, allocator, io, secret, pr, first.head, deadline, cancel, origin, retry_at, .reviews, &checks, &reviews);
    var last_response = try backend.get(test_mode, allocator, io, secret, .{ .pr = pr }, deadline, cancel, origin, null);
    defer last_response.deinit(allocator);
    try responseStatus(&last_response, @intCast(std.Io.Clock.real.now(io).toSeconds()), retry_at);
    var last_json = try json(&wiping, &last_response);
    defer last_json.deinit();
    const last = try parse.pull(last_json.value);
    if (!std.mem.eql(u8, &first.head, &last.head)) return error.HeadChanged;
    const open = last.lifecycle == .open or last.lifecycle == .draft;
    const now: i64 = @intCast(std.Io.Clock.real.now(io).toSeconds());
    const rest_exhausted = exhausted(&last_response);
    if (open and rest_exhausted) optionalRateLimit(&last_response, now, retry_at);
    var metadata = parse.metadata(last_json.value, metadata_sets);
    var discussion_poll: ?discussion.Poll = null;
    const read_discussion = if (comptime @hasField(@TypeOf(backend.*), "schedule"))
        open or backend.discussion_window == .include_terminal
    else
        false;
    if ((open or read_discussion) and !rest_exhausted and graphql_backoff.canRead(now)) {
        const optional_deadline = if (open) deadline else boundedTerminalDeadline(io, deadline);
        var graphql: OptionalGraphql(test_mode, @TypeOf(backend)) = .{
            .allocator = allocator,
            .io = io,
            .secret = secret,
            .deadline = optional_deadline,
            .cancel = cancel,
            .origin = origin,
            .backend = backend,
            .backoff = graphql_backoff,
            .wiping = &wiping,
        };
        if (open) if (metadata.base) |base| {
            metadata.queue = try optionalQueue(&graphql, pr, last.head, base);
        };
        if (comptime @hasField(@TypeOf(backend.*), "schedule")) {
            if (read_discussion and graphql_backoff.canRead(now)) {
                discussion_poll = try collectDiscussion(&graphql, pr, last.head, login, backend.schedule);
            }
        }
    }
    return .{ .checks = check_buffer, .reviews = review_buffer, .discussion_poll = discussion_poll, .observation = .{
        .observed_at = observed_at,
        .head_before = first.head,
        .head_after = last.head,
        .lifecycle = last.lifecycle,
        .checks = check_buffer[0..checks.len],
        .runs_coverage = if (runs_complete) .complete else .partial,
        .statuses_coverage = if (statuses_complete) .complete else .partial,
        .reviews = review_buffer[0..reviews.len],
        .reviews_coverage = if (reviews_complete) .complete else .partial,
        .review_requested = last.review_requested,
        .metadata = metadata,
        .discussion_samples = if (discussion_poll) |poll| poll.samples() else &.{},
    } };
}

fn boundedTerminalDeadline(io: std.Io, deadline: transport.Deadline) transport.Deadline {
    const limit = std.Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromMilliseconds(terminal_discussion_ms), .clock = .awake });
    return if (limit.raw.nanoseconds < deadline.raw.nanoseconds) limit else deadline;
}

noinline fn collectDiscussion(graphql: anytype, pr: watch.PrKey, head: watch.Digest, login: []const u8, schedule: *DiscussionSchedule) error{Cancelled}!?discussion.Poll {
    var reader: DiscussionReader(@TypeOf(graphql)) = .{ .allocator = graphql.allocator, .graphql = graphql, .head = head };
    // Visibility is the verified account view, not proof that GitHub deleted an omitted item.
    // If collection fails, including while allocating the poll, omit the discussion
    // samples so none can establish coverage. The finished REST poll is still valid.
    return discussion.collect(graphql.allocator, .{ .owner = pr.owner, .repo = pr.repo, .number = pr.number }, std.hash.Wyhash.hash(0, login), schedule, &reader) catch |err| switch (err) {
        error.Cancelled => error.Cancelled,
        else => null,
    };
}

fn optionalQueue(graphql: anytype, pr: watch.PrKey, head: watch.Digest, base: watch.Base) error{Cancelled}!?watch.QueueMembership {
    var parsed = (try graphql.read(.{ .merge_queue = pr })) orelse return null;
    defer parsed.deinit();
    // An invalid or mismatched queue response leaves membership unconfirmed.
    return parse.mergeQueue(parsed.value, head, base) catch null;
}

const Kind = enum { runs, statuses, reviews };
fn pages(comptime test_mode: bool, backend: anytype, allocator: std.mem.Allocator, io: std.Io, secret: *const transport.Secret, pr: watch.PrKey, head: watch.Digest, deadline: transport.Deadline, cancel: transport.Cancel, origin: []const u8, retry_at: *?i64, kind: Kind, checks: *parse.Checks, reviews: *parse.Reviews) !bool {
    var wiping: secrets.WipingAllocator = .{ .backing = allocator };
    var page: u8 = 1;
    var count: usize = 0;
    var expected: ?u64 = null;
    while (page <= watch.observation_page_limit) : (page += 1) {
        const endpoint: transport.Endpoint = switch (kind) {
            .runs => .{ .check_runs = .{ .pr = pr, .head = head, .page = page } },
            .statuses => .{ .status = .{ .pr = pr, .head = head, .page = page } },
            .reviews => .{ .reviews = .{ .pr = pr, .page = page } },
        };
        var response = backend.get(test_mode, allocator, io, secret, endpoint, deadline, cancel, origin, head) catch |err| switch (err) {
            else => return err,
        };
        defer response.deinit(allocator);
        responseStatus(&response, @intCast(std.Io.Clock.real.now(io).toSeconds()), retry_at) catch |err| switch (err) {
            error.AuthenticationFailed, error.RateLimited => return err,
            else => return false,
        };
        if (!validLinks(response.link, pr, head, kind)) return false;
        var parsed = json(&wiping, &response) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return false,
        };
        defer parsed.deinit();
        const checks_before = checks.len;
        const reviews_before = reviews.len;
        const result = switch (kind) {
            .runs => parse.checks(parsed.value, head, checks),
            .statuses => parse.statuses(parsed.value, head, checks),
            .reviews => parse.reviews(parsed.value, head, reviews),
        } catch return false;
        switch (kind) {
            .runs, .statuses => for (checks.items[checks_before..checks.len], checks_before..) |item, i| {
                for (checks.items[0..i]) |previous| {
                    if (std.meta.activeTag(item.data) == std.meta.activeTag(previous.data) and item.id == previous.id) return false;
                }
            },
            .reviews => for (reviews.items[reviews_before..reviews.len], reviews_before..) |item, i| {
                for (reviews.items[0..i]) |previous| if (item.id == previous.id) {
                    return false;
                };
            },
        }
        count += result.count;
        if (result.total) |total| {
            if (expected) |previous| if (previous != total) return false;
            expected = total;
            if (count > total) return false;
        }
        if (result.count < watch.observation_page_size) {
            const has_next = if (response.link) |link| std.mem.indexOf(u8, link, "; rel=\"next\"") != null else false;
            return !has_next and (if (expected) |total| count == total else true);
        }
    }
    return false;
}

fn validLinks(link: ?[]const u8, pr: watch.PrKey, head: watch.Digest, kind: Kind) bool {
    const text = link orelse return true;
    var buffer: [512]u8 = undefined;
    const prefix = switch (kind) {
        .reviews => std.fmt.bufPrint(&buffer, "https://api.github.com/repos/{s}/{s}/pulls/{d}/reviews?", .{ pr.owner, pr.repo, pr.number }),
        .runs => std.fmt.bufPrint(&buffer, "https://api.github.com/repos/{s}/{s}/commits/{s}/check-runs?", .{ pr.owner, pr.repo, std.fmt.bytesToHex(head, .lower) }),
        .statuses => std.fmt.bufPrint(&buffer, "https://api.github.com/repos/{s}/{s}/commits/{s}/status?", .{ pr.owner, pr.repo, std.fmt.bytesToHex(head, .lower) }),
    } catch return false;
    var entries = std.mem.splitScalar(u8, text, ',');
    while (entries.next()) |entry_raw| {
        const entry = std.mem.trim(u8, entry_raw, " ");
        if (entry.len < 4 or entry[0] != '<') return false;
        const end = std.mem.indexOfScalar(u8, entry, '>') orelse return false;
        const url = entry[1..end];
        if (!std.mem.startsWith(u8, url, prefix)) return false;
        const query = url[prefix.len..];
        var parts = std.mem.splitScalar(u8, query, '&');
        var per_page = false;
        var page_number = false;
        var all_runs = false;
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, std.fmt.comptimePrint("per_page={d}", .{watch.observation_page_size})) and !per_page) {
                per_page = true;
            } else if (std.mem.startsWith(u8, part, "page=") and !page_number) {
                const number = part[5..];
                if (number.len == 0) return false;
                for (number) |c| if (!std.ascii.isDigit(c)) return false;
                const n = std.fmt.parseInt(u16, number, 10) catch return false;
                if (n == 0) return false;
                page_number = true;
            } else if (kind == .runs and std.mem.eql(u8, part, "filter=all") and !all_runs) {
                all_runs = true;
            } else return false;
        }
        if (!per_page or !page_number or (kind == .runs and !all_runs)) return false;
        const rel = std.mem.trim(u8, entry[end + 1 ..], " ");
        if (!std.mem.eql(u8, rel, "; rel=\"next\"") and !std.mem.eql(u8, rel, "; rel=\"last\"") and !std.mem.eql(u8, rel, "; rel=\"prev\"") and !std.mem.eql(u8, rel, "; rel=\"first\"")) return false;
    }
    return true;
}

test "PRW-6 pagination links stay on the approved endpoint" {
    const pr: watch.PrKey = .{ .owner = "org", .repo = "repo", .number = 5 };
    const head: watch.Digest = @splat(0);
    try std.testing.expect(validLinks(null, pr, head, .reviews));
    try std.testing.expect(validLinks("<https://api.github.com/repos/org/repo/pulls/5/reviews?page=2&per_page=100>; rel=\"next\"", pr, head, .reviews));
    try std.testing.expect(validLinks("<https://api.github.com/repos/org/repo/pulls/5/reviews?per_page=100&page=2>; rel=\"next\"", pr, head, .reviews));
    try std.testing.expect(validLinks("<https://api.github.com/repos/org/repo/commits/0000000000000000000000000000000000000000/check-runs?per_page=100&page=2&filter=all>; rel=\"next\"", pr, head, .runs));
    try std.testing.expect(validLinks("<https://api.github.com/repos/org/repo/commits/0000000000000000000000000000000000000000/check-runs?filter=all&page=2&per_page=100>; rel=\"next\"", pr, head, .runs));
    try std.testing.expect(!validLinks("<https://api.github.com/repos/org/repo/commits/0000000000000000000000000000000000000000/check-runs?per_page=100&page=2>; rel=\"next\"", pr, head, .runs));
    try std.testing.expect(!validLinks("<https://api.github.com/repos/org/repo/commits/0000000000000000000000000000000000000000/check-runs?per_page=100&page=2&filter=latest>; rel=\"next\"", pr, head, .runs));
    const bad = [_][]const u8{
        "<https://evil.example/repos/org/repo/pulls/5/reviews?per_page=100&page=2>; rel=\"next\"",
        "<https://api.github.com/repos/org/other/pulls/5/reviews?per_page=100&page=2>; rel=\"next\"",
        "<https://api.github.com/repos/org/repo/pulls/5/reviews?per_page=100&page=2&access_token=x>; rel=\"next\"",
        "<https://api.github.com/repos/org/repo/pulls/5/reviews?per_page=100&page=0>; rel=\"next\"",
        "<https://api.github.com/repos/org/repo/pulls/5/reviews?per_page=100&page=+2>; rel=\"next\"",
        "<https://api.github.com/repos/org/repo/pulls/5/reviews?page=2&per_page=100&page=3>; rel=\"next\"",
        "<https://api.github.com/repos/org/repo/pulls/5/reviews?page=2&per_page=100&per_page=100>; rel=\"next\"",
        "<https://api.github.com/repos/org/repo/pulls/5/reviews?page=2&per_page=100&filter=all>; rel=\"next\"",
        "<https://api.github.com/repos/org/repo/pulls/5/reviews?per_page=100&page=2>; rel=\"other\"",
    };
    for (bad) |link| try std.testing.expect(!validLinks(link, pr, head, .reviews));
}

test "PRW-15 rate limits expose only bounded retry times" {
    var retry: ?i64 = null;
    var response: struct { status: u16 = 429, retry_after: ?[]const u8 = "90", rate_reset: ?[]const u8 = "1300", rate_remaining: ?[]const u8 = null } = .{};
    try std.testing.expectError(error.RateLimited, responseStatus(&response, 1000, &retry));
    try std.testing.expectEqual(@as(?i64, 1300), retry);
    response.status = 403;
    response.rate_remaining = "0";
    response.retry_after = "999999999";
    retry = null;
    try std.testing.expectError(error.RateLimited, responseStatus(&response, 1000, &retry));
    try std.testing.expectEqual(@as(?i64, 1000 + watch.max_retry_seconds), retry);
    response.rate_remaining = null;
    response.rate_reset = null;
    response.retry_after = "Tue, 14 Nov 2023 22:13:21 GMT";
    retry = null;
    try std.testing.expectError(error.RateLimited, responseStatus(&response, 1_700_000_000, &retry));
    try std.testing.expectEqual(@as(?i64, 1_700_000_001), retry);
    response.retry_after = "Tuesday, 14-Nov-23 22:13:21 GMT";
    retry = null;
    try std.testing.expectError(error.RateLimited, responseStatus(&response, 1_700_000_000, &retry));
    try std.testing.expectEqual(@as(?i64, 1_700_000_001), retry);
    response.retry_after = "not a date";
    retry = null;
    try std.testing.expectError(error.RateLimited, responseStatus(&response, 1_700_000_000, &retry));
    try std.testing.expectEqual(@as(?i64, null), retry);
    response.status = 401;
    try std.testing.expectError(error.AuthenticationFailed, responseStatus(&response, 1000, &retry));
    response.status = 404;
    try std.testing.expectError(error.AccessDenied, responseStatus(&response, 1000, &retry));
    response.status = 403;
    response.rate_remaining = null;
    response.retry_after = null;
    try std.testing.expectError(error.AccessDenied, responseStatus(&response, 1000, &retry));
}

const Fixture = struct {
    const Mode = enum { normal, stale, partial, pages, checks_limit, oversized_page, redirected, cancelled, rate_limited, unreachable_network };
    const Response = struct {
        status: u16 = 200,
        body: []const u8,
        link: ?[]const u8 = null,
        retry_after: ?[]const u8 = null,
        rate_remaining: ?[]const u8 = null,
        rate_reset: ?[]const u8 = null,
        fn deinit(_: *@This(), _: std.mem.Allocator) void {}
    };
    mode: Mode,
    full_page: []const u8,
    check_pages: []const []const u8 = &.{},
    pr_calls: usize = 0,
    review_calls: usize = 0,
    check_calls: usize = 0,
    fn acquire(_: *Fixture) bool {
        return true;
    }

    fn readGraphql(_: *Fixture, comptime _: bool, _: std.mem.Allocator, _: std.Io, _: *const transport.Secret, _: transport.GraphqlRequest, _: transport.Deadline, _: transport.Cancel, _: []const u8) !Response {
        @panic("legacy REST fixture does not advertise a merge queue target");
    }

    fn get(self: *Fixture, comptime _: bool, _: std.mem.Allocator, _: std.Io, _: *const transport.Secret, endpoint: transport.Endpoint, _: transport.Deadline, _: transport.Cancel, _: []const u8, _: ?watch.Digest) anyerror!Response {
        const pr_a = "{\"head\":{\"sha\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"},\"state\":\"open\",\"draft\":false,\"merged_at\":null,\"requested_reviewers\":[],\"requested_teams\":[]}";
        const pr_b = "{\"head\":{\"sha\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"},\"state\":\"open\",\"draft\":false,\"merged_at\":null,\"requested_reviewers\":[],\"requested_teams\":[]}";
        return switch (endpoint) {
            .identity => .{ .body = "{\"login\":\"Alice\"}" },
            .pr => blk: {
                self.pr_calls += 1;
                break :blk .{ .body = if (self.mode == .stale and self.pr_calls == 2) pr_b else pr_a };
            },
            .check_runs => |request| blk: {
                self.check_calls += 1;
                if (self.mode == .cancelled) return error.Cancelled;
                if (self.mode == .unreachable_network) return error.RequestFailed;
                if (self.mode == .rate_limited) break :blk .{ .status = 429, .body = "", .retry_after = "30" };
                if (self.mode == .checks_limit) break :blk .{ .body = self.check_pages[request.page - 1] };
                if (self.mode == .oversized_page) break :blk .{ .body = self.check_pages[self.check_pages.len - 1] };
                break :blk .{ .body = "{\"total_count\":0,\"check_runs\":[]}" };
            },
            .status => .{ .body = if (self.mode == .partial) "{\"sha\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"total_count\":1,\"statuses\":[]}" else "{\"sha\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"total_count\":0,\"statuses\":[]}" },
            .reviews => blk: {
                self.review_calls += 1;
                if (self.mode == .redirected) break :blk .{ .status = 302, .body = "" };
                if (self.mode == .pages) break :blk .{ .body = self.full_page };
                break :blk .{ .body = "[]" };
            },
        };
    }
};

test "PRW-16 fetch rejects stale heads and bounds incomplete collections" {
    const allocator = std.testing.allocator;
    var full: std.ArrayList(u8) = .empty;
    defer full.deinit(allocator);
    try full.appendSlice(allocator, "[");
    for (0..100) |i| {
        if (i > 0) try full.appendSlice(allocator, ",");
        try full.appendSlice(allocator, "{\"state\":\"PENDING\"}");
    }
    try full.appendSlice(allocator, "]");
    var check_pages: [watch.observation_page_limit + 1][]const u8 = undefined;
    var initialized: usize = 0;
    defer for (check_pages[0..initialized]) |body| allocator.free(body);
    for (0..check_pages.len) |page| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(allocator);
        const oversized = page == watch.observation_page_limit;
        const page_count: usize = if (oversized) watch.observation_page_size + 1 else watch.observation_page_size;
        const header = try std.fmt.allocPrint(allocator, "{{\"total_count\":{d},\"check_runs\":[", .{if (oversized) page_count else watch.observation_page_limit * watch.observation_page_size});
        defer allocator.free(header);
        try body.appendSlice(allocator, header);
        for (0..page_count) |index| {
            if (index > 0) try body.appendSlice(allocator, ",");
            const run = try std.fmt.allocPrint(allocator, "{{\"head_sha\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"id\":{d},\"app\":{{\"id\":7}},\"check_suite\":{{\"id\":1}},\"name\":\"ci\",\"status\":\"completed\",\"conclusion\":\"success\"}}", .{page * 100 + index + 1});
            defer allocator.free(run);
            try body.appendSlice(allocator, run);
        }
        try body.appendSlice(allocator, "]}");
        check_pages[page] = try body.toOwnedSlice(allocator);
        initialized += 1;
    }
    const secret: transport.Secret = .{ .bytes = &.{} };
    const pr: watch.PrKey = .{ .owner = "org", .repo = "repo", .number = 1 };
    const deadline = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    var cancelled: std.atomic.Value(bool) = .init(false);
    var metadata_sets: watch.MetadataSets = undefined;
    inline for (.{ Fixture.Mode.normal, .partial, .pages, .checks_limit, .oversized_page, .redirected }) |mode| {
        var fixture: Fixture = .{ .mode = mode, .full_page = full.items, .check_pages = &check_pages };
        var retry: ?i64 = null;
        var graphql_backoff: GraphqlBackoff = .{};
        var result = try fetchInternal(false, &fixture, allocator, std.testing.io, &secret, "alice", pr, 1, deadline, &cancelled, "", &metadata_sets, &graphql_backoff, &retry);
        defer result.deinit(allocator);
        const runs_coverage: watch.Coverage = if (mode == .checks_limit or mode == .oversized_page) .partial else .complete;
        const statuses_coverage: watch.Coverage = if (mode == .partial) .partial else .complete;
        const reviews_coverage: watch.Coverage = if (mode == .pages or mode == .redirected) .partial else .complete;
        try std.testing.expectEqual(runs_coverage, result.observation.runs_coverage);
        try std.testing.expectEqual(statuses_coverage, result.observation.statuses_coverage);
        try std.testing.expectEqual(reviews_coverage, result.observation.reviews_coverage);
        if (mode == .pages) try std.testing.expectEqual(@as(usize, 10), fixture.review_calls);
        if (mode == .checks_limit) try std.testing.expectEqual(@as(usize, watch.observation_page_limit), fixture.check_calls);
        if (mode == .oversized_page) try std.testing.expectEqual(@as(usize, 1), fixture.check_calls);
    }
    inline for (.{ Fixture.Mode.stale, .cancelled, .rate_limited, .unreachable_network }) |mode| {
        var fixture: Fixture = .{ .mode = mode, .full_page = full.items };
        var retry: ?i64 = null;
        const expected = switch (mode) {
            .stale => error.HeadChanged,
            .cancelled => error.Cancelled,
            .rate_limited => error.RateLimited,
            .unreachable_network => error.RequestFailed,
            else => unreachable,
        };
        var graphql_backoff: GraphqlBackoff = .{};
        try std.testing.expectError(expected, fetchInternal(false, &fixture, allocator, std.testing.io, &secret, "alice", pr, 1, deadline, &cancelled, "", &metadata_sets, &graphql_backoff, &retry));
        if (mode == .rate_limited) try std.testing.expect(retry != null);
    }
}

test "PRW-22 response parsing wipes decoded temporary data" {
    const Observer = struct {
        child: std.mem.Allocator,
        frees: usize = 0,
        all_zero: bool = true,
        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
        }
        fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            return self.child.rawAlloc(len, alignment, ret);
        }
        fn free(ptr: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ret: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.frees += 1;
            for (bytes) |byte| if (byte != 0) {
                self.all_zero = false;
            };
            self.child.rawFree(bytes, alignment, ret);
        }
    };
    var observer: Observer = .{ .child = std.testing.allocator };
    var wiping: secrets.WipingAllocator = .{ .backing = observer.allocator() };
    const response = .{ .status = @as(u16, 200), .body = "{\"value\":\"s\\u0065cret\"}" };
    var parsed = try json(&wiping, &response);
    try std.testing.expectEqualStrings("secret", parsed.value.object.get("value").?.string);
    parsed.deinit();
    try std.testing.expect(observer.frees > 0);
    try std.testing.expect(observer.all_zero);
}

test "PRW-209 an optional queue read preserves the REST observation within the supplied request budget" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const test_poll = @import("test_poll");
    const Peer = @import("http").testing.Peer;
    const head = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const pull_path = "/repos/org/repo/pulls/1";
    const base_path = "/repos/org/repo/commits/" ++ head;
    const ordered = [_][]const u8{ "/user", pull_path, base_path ++ "/check-runs?per_page=100&page=1&filter=all", base_path ++ "/status?per_page=100&page=1", pull_path ++ "/reviews?per_page=100&page=1", pull_path, "/graphql" };
    const Case = struct {
        status: u16 = 200,
        queue_json: []const u8 = "{\"data\":{\"repository\":{\"pullRequest\":{\"headRefOid\":\"" ++ head ++ "\",\"baseRefOid\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"baseRefName\":\"main\",\"mergeQueueEntry\":null}}}}",
        requests: usize = ordered.len,
        grants: usize = ordered.len,
        acquires: usize = ordered.len + 1,
        queue_absent: bool = false,
        rate_hint: bool = false,
        deferred_queue: bool = false,
        rest_exhausted: bool = false,
        cached_rest: bool = false,
        base_missing: bool = false,
        terminal: bool = false,
    };
    const Loopback = struct {
        case: Case,
        seen: usize = 0,
        agrees: bool = true,
        acquires: usize = 0,
        done: std.atomic.Value(bool) = .init(false),

        fn allow(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.acquires += 1;
            return self.acquires <= self.case.grants;
        }

        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            const self: *@This() = @ptrCast(@alignCast(peer.options.context.?));
            const index = self.seen;
            self.seen += 1;
            if (index >= ordered.len or !std.mem.eql(u8, stream.path.items, ordered[index]) or
                !std.mem.eql(u8, stream.authorization.items, "Bearer bound-watch-credential") or
                !std.mem.eql(u8, stream.method.items, if (index == 6) "POST" else "GET"))
            {
                self.agrees = false;
                return peer.respond(stream, 404, "{}");
            }
            const metadata_with_base = ",\"draft\":false,\"requested_reviewers\":[],\"requested_teams\":[],\"mergeable\":true,\"base\":{\"repo\":{\"id\":7},\"ref\":\"main\",\"sha\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"}}";
            const pull = "{\"head\":{\"sha\":\"" ++ head ++ "\"},";
            const open_prefix = pull ++ "\"state\":\"open\",\"merged_at\":null";
            const open_pull = if (self.case.base_missing) open_prefix ++ ",\"draft\":false,\"requested_reviewers\":[],\"requested_teams\":[],\"mergeable\":true}" else open_prefix ++ metadata_with_base;
            if (index == 6) return peer.respond(stream, self.case.status, self.case.queue_json);
            const body = switch (index) {
                0 => "{\"login\":\"Alice\"}",
                1 => open_pull,
                2 => "{\"total_count\":0,\"check_runs\":[]}",
                3 => "{\"sha\":\"" ++ head ++ "\",\"total_count\":0,\"statuses\":[]}",
                4 => "[]",
                5 => if (self.case.terminal) pull ++ "\"state\":\"closed\",\"merged_at\":\"yes\"" ++ metadata_with_base else open_pull,
                else => unreachable,
            };
            if (index == 1 and self.case.cached_rest) return peer.respondHeaders(stream, 200, body, &.{.{ .name = "etag", .value = "\"first-pull\"" }});
            if (index == 5 and self.case.rest_exhausted) return peer.respondHeaders(stream, if (self.case.cached_rest) 304 else 200, if (self.case.cached_rest) "" else body, &.{
                .{ .name = "x-ratelimit-remaining", .value = "0" },
                .{ .name = "retry-after", .value = "120" },
            });
            peer.respond(stream, 200, body);
        }

        fn read(self: *@This(), origin: []const u8, deadline: transport.Deadline, cancelled: *std.atomic.Value(bool), metadata: *watch.MetadataSets, backoff: *GraphqlBackoff, retry: *?i64) anyerror!Result {
            defer self.done.store(true, .release);
            var cache: pressure.Cache = .{};
            defer cache.deinit(allocator);
            var token = "bound-watch-credential".*;
            const secret: transport.Secret = .{ .bytes = &token };
            const budget: Budget = .{ .context = self, .acquire = allow };
            var schedule: DiscussionSchedule = .{};
            return fetchForTest(allocator, io, &secret, "alice", .{ .owner = "org", .repo = "repo", .number = 1 }, 1, deadline, cancelled, origin, &cache, &budget, metadata, &schedule, .open_only, backoff, retry);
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
    for ([_]Case{
        .{ .queue_absent = true },
        .{ .status = 403, .acquires = 7 },
        .{ .status = 401, .acquires = 7 },
        .{ .status = 429, .acquires = 7, .rate_hint = true },
        .{ .queue_json = "{\"errors\":[{\"type\":\"RATE_LIMITED\"}]}", .acquires = 7, .rate_hint = true },
        .{ .queue_json = "{\"errors\":[{\"type\":\"FORBIDDEN\"}]}" },
        .{ .queue_json = "not json" },
        .{ .requests = 6, .acquires = 7, .grants = 6 },
        .{ .requests = 6, .acquires = 6, .deferred_queue = true },
        .{ .requests = 6, .acquires = 6, .rest_exhausted = true },
        .{ .requests = 6, .acquires = 6, .rest_exhausted = true, .base_missing = true },
        .{ .requests = 6, .acquires = 6, .rest_exhausted = true, .cached_rest = true },
        .{ .requests = 6, .acquires = 6, .rest_exhausted = true, .cached_rest = true, .base_missing = true },
        .{ .requests = 6, .acquires = 6, .terminal = true },
        .{ .requests = 6, .acquires = 6, .terminal = true, .deferred_queue = true },
    }) |case| {
        var fixture: Loopback = .{ .case = case };
        const peer = try Peer.start(allocator, .{ .context = &fixture, .on_request = Loopback.respond });
        defer peer.stop();
        const origin = peer.url()[0 .. peer.url().len - "/v1/responses".len];
        const deadline = test_poll.after(io, .fromSeconds(60));
        var cancelled: std.atomic.Value(bool) = .init(false);
        const metadata = try allocator.create(watch.MetadataSets);
        defer allocator.destroy(metadata);
        var retry: ?i64 = null;
        var backoff: GraphqlBackoff = .{ .retry_at = if (case.deferred_queue) std.math.maxInt(i64) else null };
        var pending = try std.Io.concurrent(io, Loopback.read, .{ &fixture, origin, deadline, &cancelled, metadata, &backoff, &retry });
        var joined = false;
        defer if (!joined) {
            cancelled.store(true, .release);
            if (pending.cancel(io)) |result| {
                var observed = result;
                observed.deinit(allocator);
            } else |_| {}
        };
        try test_poll.waitUntil(io, deadline, Loopback.Pump{ .peer = peer, .done = &fixture.done }, Loopback.Pump.step);
        const result = pending.await(io);
        joined = true;
        var observed = result catch |err| {
            std.debug.print("queue fixture failed: cached={} exhausted={} base_missing={} seen={} err={s}\n", .{ case.cached_rest, case.rest_exhausted, case.base_missing, fixture.seen, @errorName(err) });
            return err;
        };
        defer observed.deinit(allocator);
        try std.testing.expect(fixture.agrees);
        try std.testing.expectEqual(case.requests, fixture.seen);
        try std.testing.expectEqual(case.acquires, fixture.acquires);
        try std.testing.expectEqual(@as(?bool, true), observed.observation.metadata.mergeable);
        try std.testing.expectEqual(if (case.terminal) watch.Lifecycle.merged else .open, observed.observation.lifecycle);
        try std.testing.expectEqual(if (case.queue_absent) @as(?watch.QueueMembership, .absent) else null, observed.observation.metadata.queue);
        try std.testing.expectEqual(case.rest_exhausted, retry != null);
        try std.testing.expectEqual(case.rate_hint or case.deferred_queue, backoff.retry_at != null);
    }
}
