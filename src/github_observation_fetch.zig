const rest_link = @import("github_rest_link.zig");
const std = @import("std");
const Pool = @import("github_watch_file.zig").Pool;
const watch = @import("github_pr_watch.zig");
const parse = @import("github_observation.zig");
const transport = @import("github_transport.zig");
const discussion = @import("github_discussion_fetch.zig");
const discussion_parse = @import("github_discussion.zig");
const discussion_request = @import("github_discussion_request.zig");
const workflow = @import("github_workflow_poll.zig");
const pressure = @import("github_watch_pressure.zig");
const github_reply = @import("github_reply.zig");
const secrets = @import("secret_value.zig");

pub const DiscussionSchedule = discussion.Schedule;
pub const DiscussionWindow = enum { open_only, include_terminal };

pub const Budget = struct { context: *anyopaque, acquire: *const fn (*anyopaque) bool, acquireOptional: *const fn (*anyopaque) bool };

pub const OptionalState = struct {
    discussion: DiscussionSchedule = .{},
    workflow: workflow.State = .{},
    actions_rest_backoff: SourceBackoff = .{},
    first: u8 = 0,

    pub fn init(self: *OptionalState) void {
        self.discussion = .{};
        self.workflow.init();
        self.actions_rest_backoff = .{};
        self.first = 0;
    }

    fn actionsBackoff(self: *OptionalState, request: workflow.Read, graphql_backoff: *SourceBackoff) *SourceBackoff {
        return switch (request) {
            .rest => &self.actions_rest_backoff,
            .rollup => graphql_backoff,
        };
    }
};

pub const SourceBackoff = struct {
    retry_at: ?i64 = null,

    fn canRead(self: SourceBackoff, now: i64) bool {
        return now >= (self.retry_at orelse return true);
    }

    fn limited(self: *SourceBackoff, reply: github_reply.Reply, now: i64) void {
        self.retry_at = reply.optionalRetryAt(now);
    }
};

pub const Result = struct {
    observation: watch.Observation,
    checks: []watch.ObservedCheck,
    reviews: []watch.Review,
    discussion_poll: ?discussion.Poll = null,
    attempts: workflow.Sample = .{},
    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        allocator.free(self.checks);
        allocator.free(self.reviews);
        if (self.discussion_poll) |poll| poll.deinit(allocator);
        allocator.free(self.attempts.current);
        allocator.free(self.attempts.exact);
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

fn replyOf(response: anytype) github_reply.Reply {
    return .{ .status = response.status, .retry_after = response.retry_after, .rate_reset = response.rate_reset, .rate_remaining = response.rate_remaining };
}

fn responseStatus(response: anytype, now: i64, retry_at: *?i64) !void {
    const reply = replyOf(response);
    reply.admit() catch |err| {
        if (err == error.RateLimited) if (reply.retryAt(now)) |when| {
            retry_at.* = when;
        };
        return err;
    };
}

pub fn fetch(allocator: std.mem.Allocator, io: std.Io, secret: *const transport.Secret, login: []const u8, pr: watch.PrKey, observed_at: i64, deadline: transport.Deadline, cancel: transport.Cancel, cache: *pressure.Cache, budget: *const Budget, metadata_sets: *watch.MetadataSets, optional: *OptionalState, discussion_window: DiscussionWindow, tracker: *const watch.AttemptTracker, graphql_backoff: *SourceBackoff, retry_at: *?i64) !Result {
    retry_at.* = null;
    var backend: Backend = .{ .cache = cache, .budget = budget, .login = login, .optional = optional, .discussion_window = discussion_window, .tracker = tracker };
    return fetchInternal(false, &backend, allocator, io, secret, login, pr, observed_at, deadline, cancel, "https://api.github.com", metadata_sets, graphql_backoff, retry_at);
}

pub const fetchForTest = if (@import("builtin").is_test or @import("build_options").test_pauses) fetchLoopback else {};
fn fetchLoopback(allocator: std.mem.Allocator, io: std.Io, secret: *const transport.Secret, login: []const u8, pr: watch.PrKey, observed_at: i64, deadline: transport.Deadline, cancel: transport.Cancel, origin: []const u8, cache: *pressure.Cache, budget: *const Budget, metadata_sets: *watch.MetadataSets, optional: *OptionalState, discussion_window: DiscussionWindow, tracker: *const watch.AttemptTracker, graphql_backoff: *SourceBackoff, retry_at: *?i64) !Result {
    retry_at.* = null;
    var backend: Backend = .{ .cache = cache, .budget = budget, .login = login, .optional = optional, .discussion_window = discussion_window, .tracker = tracker };
    return fetchInternal(true, &backend, allocator, io, secret, login, pr, observed_at, deadline, cancel, origin, metadata_sets, graphql_backoff, retry_at);
}

const Backend = struct {
    cache: *pressure.Cache,
    budget: *const Budget,
    login: []const u8,
    optional: *OptionalState,
    tracker: *const watch.AttemptTracker,
    discussion_window: DiscussionWindow,

    fn acquireOptional(self: *Backend) bool {
        return self.budget.acquireOptional(self.budget.context);
    }

    fn get(self: *Backend, comptime test_mode: bool, allocator: std.mem.Allocator, io: std.Io, secret: *const transport.Secret, endpoint: transport.Endpoint, deadline: transport.Deadline, cancel: transport.Cancel, origin: []const u8, validator: ?[]const u8) !transport.Response {
        if (cancel.load(.acquire)) return error.Cancelled;
        if (!self.budget.acquire(self.budget.context)) return error.RequestBudgetExhausted;
        if (comptime test_mode) return transport.getForTest(allocator, io, secret, endpoint, validator, deadline, cancel, origin);
        return transport.get(allocator, io, secret, endpoint, validator, deadline, cancel);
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
        backoff: *SourceBackoff,
        wiping: *secrets.WipingAllocator,
        stopped: bool = false,
        requests: usize = 0,

        fn read(self: *@This(), request: transport.GraphqlRequest) error{Cancelled}!?std.json.Parsed(std.json.Value) {
            transport.check(self.io, self.deadline, self.cancel) catch |err| switch (err) {
                error.Cancelled => return error.Cancelled,
                error.Timeout => return null,
            };
            const started: i64 = @intCast(std.Io.Clock.real.now(self.io).toSeconds());
            if (!self.canRead(started)) return null;
            if (!self.backend.acquireOptional()) {
                self.stopped = true;
                return null;
            }

            self.requests += 1;

            var response = self.backend.readGraphql(test_mode, self.allocator, self.io, self.secret, request, self.deadline, self.cancel, self.origin) catch |err| switch (err) {
                error.Cancelled => return error.Cancelled,
                else => return null,
            };
            defer response.deinit(self.allocator);
            const now: i64 = @intCast(std.Io.Clock.real.now(self.io).toSeconds());
            return self.accept(request, &response, now) catch {
                self.stopped = true;
                return null;
            };
        }

        fn canRead(self: *const @This(), started: i64) bool {
            return !self.stopped and self.backoff.canRead(started);
        }

        fn accept(self: *@This(), request: transport.GraphqlRequest, response: anytype, now: i64) error{Refused}!?std.json.Parsed(std.json.Value) {
            const reply = replyOf(response);
            const verdict = reply.optional(request == .workflow_rollup and parse.reflects(self.secret.bytes, &.{response.body}));
            if (verdict.limited()) self.backoff.limited(reply, now);
            switch (verdict) {
                .refused => return error.Refused,
                .dropped => return null,
                .kept => {},
            }
            const parsed = json(self.wiping, response) catch return null;
            if (parse.graphqlRateLimited(parsed.value)) self.backoff.limited(reply, now);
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

const PullFacts = struct {
    pull: parse.Pull,
    repository_id: ?u64,
    metadata: watch.Metadata,
};

const PullRead = struct { facts: PullFacts, workflow_pull: ?workflow.WirePull, cooldown: ?i64 };

fn reflected(secret: *const transport.Secret, response: anytype) bool {
    return parse.reflects(secret.bytes, &.{ response.body, response.etag, response.link, response.rate_remaining, response.rate_reset, response.retry_after });
}

fn cachedFacts(comptime T: type, scratch: std.mem.Allocator, entry: *pressure.Entry) !T {
    return pressure.Cache.decode(T, scratch, entry) catch |err| switch (err) {
        error.Canceled => error.Cancelled,
        error.OutOfMemory => error.OutOfMemory,
        else => error.RequestFailed,
    };
}

const Conditional = struct {
    cache: ?*pressure.Cache,
    key: [32]u8,
    entry: ?*pressure.Entry,

    fn lookup(cache: ?*pressure.Cache, key: [32]u8) Conditional {
        return .{ .cache = cache, .key = key, .entry = if (cache) |value| value.get(key) else null };
    }

    fn validator(self: Conditional) ?[]const u8 {
        return if (self.entry) |entry| entry.etag else null;
    }

    fn forget(self: Conditional, allocator: std.mem.Allocator) void {
        if (self.cache) |cache| cache.forget(allocator, self.key);
    }
};

fn liveCooldown(response: anytype, now: i64) ?i64 {
    const reply = replyOf(response);
    return if (reply.exhausted()) reply.optionalRetryAt(now) else null;
}

fn validateNotModified(secret: *const transport.Secret, response: anytype) !void {
    if (response.body.len != 0 or reflected(secret, response)) return error.InvalidResponse;
}

fn copyWorkflowPull(scratch: std.mem.Allocator, entry: *pressure.Entry) !?workflow.WirePull {
    var wire = entry.workflowPull() orelse return null;
    wire.head.ref = try scratch.dupe(u8, wire.head.ref);
    wire.head.repo.owner.login = try scratch.dupe(u8, wire.head.repo.owner.login);
    return wire;
}

fn readPull(comptime test_mode: bool, backend: anytype, allocator: std.mem.Allocator, scratch: std.mem.Allocator, io: std.Io, secret: *const transport.Secret, pr: watch.PrKey, deadline: transport.Deadline, cancel: transport.Cancel, origin: []const u8, metadata_sets: *watch.MetadataSets, retry_at: *?i64) !PullRead {
    const endpoint: transport.Endpoint = .{ .pr = pr };
    const cache: ?*pressure.Cache = backend.cache;
    const key = pressure.makeKey(origin, backend.login, endpoint, null, null);
    const conditional: Conditional = .lookup(cache, key);
    var response = try backend.get(test_mode, allocator, io, secret, endpoint, deadline, cancel, origin, conditional.validator());
    defer response.deinit(allocator);
    const now: i64 = @intCast(std.Io.Clock.real.now(io).toSeconds());
    const cooldown = liveCooldown(&response, now);
    if (response.status == 304) {
        const entry = conditional.entry orelse return error.InvalidResponse;
        errdefer conditional.forget(allocator);
        try validateNotModified(secret, &response);
        const facts = try cachedFacts(PullFacts, scratch, entry);
        return .{ .facts = facts, .workflow_pull = try copyWorkflowPull(scratch, entry), .cooldown = cooldown };
    }
    try responseStatus(&response, now, retry_at);
    errdefer conditional.forget(allocator);
    const fresh = try freshPull(allocator, scratch, secret, &response, pr.number, metadata_sets);
    if (cache) |c| try c.putPull(allocator, key, fresh.validator, fresh.facts, fresh.workflow_pull);
    return .{ .facts = fresh.facts, .workflow_pull = fresh.workflow_pull, .cooldown = cooldown };
}

fn freshPull(allocator: std.mem.Allocator, scratch: std.mem.Allocator, secret: *const transport.Secret, response: anytype, number: u64, metadata_sets: *watch.MetadataSets) !struct { facts: PullFacts, workflow_pull: ?workflow.WirePull, validator: ?[]const u8 } {
    var wiping: secrets.WipingAllocator = .{ .backing = allocator };
    var parsed = try json(&wiping, response);
    defer parsed.deinit();
    const pull = try parse.pull(parsed.value);
    const workflow_pull = try workflow.pullFromJson(scratch, parsed.value);
    const facts: PullFacts = .{
        .pull = pull,
        .repository_id = parse.pullRepositoryId(parsed.value, number),
        .metadata = parse.metadata(parsed.value, metadata_sets),
    };
    const reflects_workflow = if (workflow_pull) |wire| parse.reflects(secret.bytes, &.{ wire.head.ref, wire.head.repo.owner.login }) else false;
    return .{ .facts = facts, .workflow_pull = workflow_pull, .validator = if (reflected(secret, response) or reflects_workflow) null else response.etag };
}

fn finalizePull(first_head: watch.Digest, last_read: PullRead, metadata_sets: *watch.MetadataSets, retry_at: *?i64) !struct { metadata: watch.Metadata, open: bool, rest_exhausted: bool } {
    const last = last_read.facts.pull;
    if (!std.mem.eql(u8, &first_head, &last.head)) return error.HeadChanged;
    const open = last.lifecycle == .open or last.lifecycle == .draft;
    if (open and last_read.cooldown != null) retry_at.* = last_read.cooldown;
    return .{ .metadata = last_read.facts.metadata.retainSets(metadata_sets), .open = open, .rest_exhausted = last_read.cooldown != null };
}

fn discussionSamples(poll: ?discussion.Poll) []const @import("github_discussion_compare.zig").Sample {
    return if (poll) |value| value.samples() else &.{};
}

fn fetchInternal(comptime test_mode: bool, backend: anytype, allocator: std.mem.Allocator, io: std.Io, secret: *const transport.Secret, login: []const u8, pr: watch.PrKey, observed_at: i64, deadline: transport.Deadline, cancel: transport.Cancel, origin: []const u8, metadata_sets: *watch.MetadataSets, graphql_backoff: *SourceBackoff, retry_at: *?i64) !Result {
    var wiping: secrets.WipingAllocator = .{ .backing = allocator };
    var identity_response = try backend.get(test_mode, allocator, io, secret, .identity, deadline, cancel, origin, null);
    defer identity_response.deinit(allocator);
    try responseStatus(&identity_response, @intCast(std.Io.Clock.real.now(io).toSeconds()), retry_at);
    var identity_json = try json(&wiping, &identity_response);
    defer identity_json.deinit();
    if (!parse.sameLogin(identity_json.value, login)) return error.IdentityMismatch;

    var pull_arena = std.heap.ArenaAllocator.init(wiping.allocator());
    defer pull_arena.deinit();
    const first_read = try readPull(test_mode, backend, allocator, pull_arena.allocator(), io, secret, pr, deadline, cancel, origin, metadata_sets, retry_at);
    const first = first_read.facts.pull;
    const repository_id = first_read.facts.repository_id;
    const check_buffer = try allocator.alloc(watch.ObservedCheck, 2 * watch.observation_page_limit * watch.observation_page_size);
    errdefer allocator.free(check_buffer);
    const review_buffer = try allocator.alloc(watch.Review, watch.observation_page_limit * watch.observation_page_size);
    errdefer allocator.free(review_buffer);
    var checks: parse.Checks = .{ .items = check_buffer };
    var reviews: parse.Reviews = .{ .items = review_buffer };
    const runs_coverage = try pages(test_mode, backend, allocator, io, secret, pr, first.head, repository_id, deadline, cancel, origin, retry_at, .runs, &checks, &reviews);
    const statuses_coverage = try pages(test_mode, backend, allocator, io, secret, pr, first.head, repository_id, deadline, cancel, origin, retry_at, .statuses, &checks, &reviews);
    const reviews_coverage = try pages(test_mode, backend, allocator, io, secret, pr, first.head, repository_id, deadline, cancel, origin, retry_at, .reviews, &checks, &reviews);
    const last_read = try readPull(test_mode, backend, allocator, pull_arena.allocator(), io, secret, pr, deadline, cancel, origin, metadata_sets, retry_at);
    const last = last_read.facts.pull;
    const final = try finalizePull(first.head, last_read, metadata_sets, retry_at);
    var metadata = final.metadata;
    var discussion_poll: ?discussion.Poll = null;
    errdefer if (discussion_poll) |*poll| poll.deinit(allocator);
    var attempts: workflow.Sample = .{};
    var graphql: OptionalGraphql(test_mode, @TypeOf(backend)) = .{
        .allocator = allocator,
        .io = io,
        .secret = secret,
        .deadline = deadline,
        .cancel = cancel,
        .origin = origin,
        .backend = backend,
        .backoff = graphql_backoff,
        .wiping = &wiping,
    };
    if (@TypeOf(backend.*) == Backend) {
        backend.optional.workflow.selectHead(last.head);
        const plan: parse.OptionalPlan = .of(.{ .open = final.open, .rest_exhausted = final.rest_exhausted, .first = backend.optional.first, .has_base = metadata.base != null, .terminal_discussion = backend.discussion_window == .include_terminal });
        backend.optional.first = plan.next_first;
        for (plan.slice()) |read| switch (read) {
            .queue => |ms| {
                graphql.deadline = optionalDeadline(io, deadline, ms);
                metadata.queue = try optionalQueue(&graphql, pr, last.head, metadata.base.?);
            },
            .discussion => |ms| {
                graphql.deadline = optionalDeadline(io, deadline, ms);
                discussion_poll = try collectDiscussion(&graphql, pr, last.head, login, &backend.optional.discussion);
            },
            .attempts => if (last_read.workflow_pull) |pull| {
                attempts = try optionalAttempts(test_mode, &graphql, pr, last.head, pull, deadline);
            },
        };
    } else if (queueBase(final.open, final.rest_exhausted, metadata.base)) |base| {
        metadata.queue = try optionalQueue(&graphql, pr, last.head, base);
    }
    return .{ .checks = check_buffer, .reviews = review_buffer, .discussion_poll = discussion_poll, .attempts = attempts, .observation = .{
        .observed_at = observed_at,
        .head_before = first.head,
        .head_after = last.head,
        .lifecycle = last.lifecycle,
        .checks = check_buffer[0..checks.len],
        .runs_coverage = runs_coverage,
        .statuses_coverage = statuses_coverage,
        .reviews = review_buffer[0..reviews.len],
        .reviews_coverage = reviews_coverage,
        .review_requested = last.review_requested,
        .metadata = metadata,
        .attempts = attempts,
        .discussion_samples = discussionSamples(discussion_poll),
    } };
}

noinline fn collectDiscussion(graphql: anytype, pr: watch.PrKey, head: watch.Digest, login: []const u8, schedule: *DiscussionSchedule) error{Cancelled}!?discussion.Poll {
    var reader: DiscussionReader(@TypeOf(graphql)) = .{ .allocator = graphql.allocator, .graphql = graphql, .head = head };
    const poll = (discussion.collect(graphql.allocator, .{ .owner = pr.owner, .repo = pr.repo, .number = pr.number }, std.hash.Wyhash.hash(0, login), schedule, &reader) catch |err| switch (err) {
        error.Cancelled => return error.Cancelled,
        else => return null,
    }) orelse return null;
    if (poll.reflects(graphql.secret.bytes)) {
        poll.deinit(graphql.allocator);
        return null;
    }
    return poll;
}

fn queueBase(open: bool, exhausted: bool, base: ?watch.Base) ?watch.Base {
    return if (open and !exhausted) base else null;
}

fn earlierDeadline(a: transport.Deadline, b: transport.Deadline) transport.Deadline {
    return if (a.raw.nanoseconds < b.raw.nanoseconds) a else b;
}

fn optionalDeadline(io: std.Io, deadline: transport.Deadline, milliseconds: i64) transport.Deadline {
    const local = std.Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromMilliseconds(milliseconds), .clock = .awake });
    return earlierDeadline(deadline, local);
}

noinline fn optionalAttempts(comptime test_mode: bool, graphql: anytype, pr: watch.PrKey, head: watch.Digest, pull: workflow.WirePull, deadline: transport.Deadline) !workflow.Sample {
    const allocator = graphql.allocator;
    const io = graphql.io;
    const backend = graphql.backend;
    var wiping: secrets.WipingAllocator = .{ .backing = allocator };
    var arena = std.heap.ArenaAllocator.init(wiping.allocator());
    defer arena.deinit();
    const Reader = struct {
        budget: *const Budget,
        scratch: std.mem.Allocator,
        allocator: std.mem.Allocator,
        io: std.Io,
        secret: *const transport.Secret,
        pr: watch.PrKey,
        deadline: transport.Deadline,
        cancel: transport.Cancel,
        origin: []const u8,
        graphql: @TypeOf(graphql),
        optional: *OptionalState,
        proof_reads: u8 = 0,
        rollups: std.ArrayList(std.json.Parsed(std.json.Value)) = .empty,
        proof_deadline: transport.Deadline,

        const Reply = struct { value: std.json.Value, link: ?[]const u8 };
        pub fn read(self: *@This(), request: workflow.Read) !?Reply {
            if (self.cancel.load(.acquire)) return error.Cancelled;
            if (self.deadline.durationFromNow(self.io).raw.nanoseconds <= 0) return null;

            const is_proof = request == .rollup or request.rest == .candidates;
            if (is_proof and (self.proof_reads == 6 or self.proof_deadline.durationFromNow(self.io).raw.nanoseconds <= 0)) return null;
            const limit = if (is_proof and self.proof_deadline.raw.nanoseconds < self.deadline.raw.nanoseconds) self.proof_deadline else self.deadline;
            if (request == .rollup) {
                self.graphql.deadline = limit;
                const before = self.graphql.requests;
                const parsed = try self.graphql.read(.{ .workflow_rollup = .{ .pr = self.pr, .rollup = request.rollup } });
                self.proof_reads += @intCast(self.graphql.requests - before);
                var reply = parsed orelse return null;
                errdefer reply.deinit();
                try self.rollups.append(self.scratch, reply);
                return .{ .value = reply.value, .link = null };
            }
            const backoff = self.optional.actionsBackoff(request, self.graphql.backoff);
            const started: i64 = @intCast(std.Io.Clock.real.now(self.io).toSeconds());
            if (!backoff.canRead(started) or !self.budget.acquireOptional(self.budget.context)) return null;
            if (is_proof) self.proof_reads += 1;
            var response = (if (comptime test_mode)
                transport.readWorkflowForTest(self.allocator, self.io, self.secret, self.pr, request.rest, limit, self.cancel, self.origin)
            else
                transport.readWorkflow(self.allocator, self.io, self.secret, self.pr, request.rest, limit, self.cancel)) catch |err| switch (err) {
                error.Cancelled, error.OutOfMemory => return err,
                else => return null,
            };
            defer response.deinit(self.allocator);
            const now: i64 = @intCast(std.Io.Clock.real.now(self.io).toSeconds());
            const reply = replyOf(&response);
            const verdict = reply.optional(parse.reflects(self.secret.bytes, &.{response.body}));
            if (verdict.limited()) backoff.limited(reply, now);
            if (verdict != .kept) return null;
            const value = std.json.parseFromSliceLeaky(std.json.Value, self.scratch, response.body, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return null,
            };
            return .{ .value = value, .link = if (response.link) |link| try self.scratch.dupe(u8, link) else null };
        }
    };
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    const local_deadline = start.addDuration(.{ .raw = .fromMilliseconds(2500), .clock = .awake });
    var reader: Reader = .{ .budget = backend.budget, .scratch = arena.allocator(), .allocator = allocator, .proof_deadline = start.addDuration(.{ .raw = .fromMilliseconds(1300), .clock = .awake }), .io = io, .secret = graphql.secret, .pr = pr, .deadline = earlierDeadline(deadline, local_deadline), .cancel = graphql.cancel, .origin = graphql.origin, .graphql = graphql, .optional = backend.optional };
    defer for (reader.rollups.items) |*parsed| parsed.deinit();
    const result = workflow.sample(arena.allocator(), &reader, pr, head, pull, &backend.optional.workflow, backend.tracker) catch |err| switch (err) {
        error.Cancelled => return err,
        else => return .{},
    };
    return ownAttemptSample(allocator, result);
}

fn ownAttemptSample(allocator: std.mem.Allocator, result: workflow.Sample) workflow.Sample {
    const current = allocator.dupe(@TypeOf(result.current[0]), result.current) catch return .{};
    const exact = allocator.dupe(@TypeOf(result.exact[0]), result.exact) catch {
        allocator.free(current);
        return .{};
    };
    return .{ .coverage = result.coverage, .attribution_incomplete = result.attribution_incomplete, .current = current, .exact = exact };
}

fn optionalQueue(graphql: anytype, pr: watch.PrKey, head: watch.Digest, base: watch.Base) error{Cancelled}!?watch.QueueMembership {
    var parsed = (try graphql.read(.{ .merge_queue = pr })) orelse return null;
    defer parsed.deinit();
    return parse.mergeQueue(parsed.value, head, base) catch null;
}

const Kind = enum { runs, statuses, reviews };
const PageFacts = struct {
    page: parse.Page,
    has_next: bool,
    checks: []const watch.ObservedCheck,
    reviews: []const watch.Review,
};

fn appendPage(facts: PageFacts, kind: Kind, checks: *parse.Checks, reviews: *parse.Reviews) !void {
    if (facts.page.count > watch.observation_page_size or
        facts.checks.len > checks.items.len - checks.len or
        facts.reviews.len > reviews.items.len - reviews.len) return error.InvalidResponse;
    switch (kind) {
        .runs, .statuses => {
            if (facts.reviews.len != 0 or facts.page.count != facts.checks.len or facts.page.total == null) return error.InvalidResponse;
            for (facts.checks) |item| {
                const tag = std.meta.activeTag(item.data);
                const expected: @TypeOf(tag) = if (kind == .runs) .check_run else .commit_status;
                if (tag != expected) return error.InvalidResponse;
            }
        },
        .reviews => if (facts.checks.len != 0 or facts.reviews.len > facts.page.count or facts.page.total != null) return error.InvalidResponse,
    }
    @memcpy(checks.items[checks.len..][0..facts.checks.len], facts.checks);
    @memcpy(reviews.items[reviews.len..][0..facts.reviews.len], facts.reviews);
    checks.len += facts.checks.len;
    reviews.len += facts.reviews.len;
}

fn pageEndpoint(kind: Kind, pr: watch.PrKey, head: watch.Digest, page: u8) transport.Endpoint {
    return switch (kind) {
        .runs => .{ .check_runs = .{ .pr = pr, .head = head, .page = page } },
        .statuses => .{ .status = .{ .pr = pr, .head = head, .page = page } },
        .reviews => .{ .reviews = .{ .pr = pr, .page = page } },
    };
}

fn conditionalEntry(cached: ?*pressure.Entry, secret: *const transport.Secret, response: anytype) ?*pressure.Entry {
    const entry = cached orelse return null;
    validateNotModified(secret, response) catch return null;
    return entry;
}

const PageSource = struct {
    endpoint: transport.Endpoint,
    repository_id: ?u64,
    kind: Kind,
    page: u8,
    head: watch.Digest,

    fn next(self: PageSource, link: ?[]const u8) !bool {
        const header = link orelse return false;
        var buffer: transport.Endpoint.PathBuffer = undefined;
        const path = try self.endpoint.path(&buffer);
        const continuation: rest_link.Continuation = if (self.kind == .runs) .{ .sequential = self.page } else .bounded_probe;
        return rest_link.validate(header, path, self.repository_id, continuation);
    }
};

fn validateReplay(source: PageSource, response: anytype, facts: PageFacts, checks: *parse.Checks, reviews: *parse.Reviews) bool {
    if (response.link != null and (source.next(response.link) catch return false) != facts.has_next) return false;
    appendPage(facts, source.kind, checks, reviews) catch return false;
    return true;
}

fn freshPage(source: PageSource, wiping: *secrets.WipingAllocator, response: anytype, checks: *parse.Checks, reviews: *parse.Reviews) error{OutOfMemory}!?PageFacts {
    const has_next = source.next(response.link) catch return null;
    var parsed = json(wiping, response) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const checks_before = checks.len;
    const reviews_before = reviews.len;
    const result = switch (source.kind) {
        .runs => parse.checks(parsed.value, source.head, checks),
        .statuses => parse.statuses(parsed.value, source.head, checks),
        .reviews => parse.reviews(parsed.value, source.head, reviews),
    } catch return null;
    return .{ .page = result, .has_next = has_next, .checks = checks.items[checks_before..checks.len], .reviews = reviews.items[reviews_before..reviews.len] };
}

fn pageVerdict(paging: *parse.Paging, facts: PageFacts, checks: *const parse.Checks, reviews: *const parse.Reviews, checks_before: usize, reviews_before: usize) parse.Paging.Verdict {
    if (checks.repeatsFrom(checks_before) or reviews.repeatsFrom(reviews_before)) return .broken;
    return paging.take(facts.page, facts.has_next);
}

fn writablePage(cache: ?*pressure.Cache, status: u16) ?*pressure.Cache {
    return if (status == 200) cache else null;
}

fn pageValidator(secret: *const transport.Secret, response: anytype) ?[]const u8 {
    return if (reflected(secret, response)) null else response.etag;
}

fn admitPage(response: anytype, now: i64, retry_at: *?i64) !bool {
    responseStatus(response, now, retry_at) catch |err| switch (err) {
        error.AuthenticationFailed, error.RateLimited => return err,
        else => return false,
    };
    return true;
}

fn pages(comptime test_mode: bool, backend: anytype, allocator: std.mem.Allocator, io: std.Io, secret: *const transport.Secret, pr: watch.PrKey, head: watch.Digest, repository_id: ?u64, deadline: transport.Deadline, cancel: transport.Cancel, origin: []const u8, retry_at: *?i64, kind: Kind, checks: *parse.Checks, reviews: *parse.Reviews) !watch.Coverage {
    var wiping: secrets.WipingAllocator = .{ .backing = allocator };
    const cache: ?*pressure.Cache = backend.cache;
    var page: u8 = 1;
    var paging: parse.Paging = .{ .ends_at_total = kind == .runs };
    while (page <= watch.observation_page_limit) : (page += 1) {
        const endpoint = pageEndpoint(kind, pr, head, page);
        const key = pressure.makeKey(origin, backend.login, endpoint, head, repository_id);
        const conditional: Conditional = .lookup(cache, key);
        var response = try backend.get(test_mode, allocator, io, secret, endpoint, deadline, cancel, origin, conditional.validator());
        defer response.deinit(allocator);
        if (response.status != 304 and !try admitPage(&response, @intCast(std.Io.Clock.real.now(io).toSeconds()), retry_at)) return .partial;
        var valid = false;
        defer if (!valid) conditional.forget(allocator);
        const checks_before = checks.len;
        const reviews_before = reviews.len;
        var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
        defer scratch.deinit();
        const source: PageSource = .{ .endpoint = endpoint, .repository_id = repository_id, .kind = kind, .page = page, .head = head };
        const facts = if (response.status == 304) blk: {
            const entry = conditionalEntry(conditional.entry, secret, &response) orelse return .partial;
            const replay = try cachedFacts(PageFacts, scratch.allocator(), entry);
            if (!validateReplay(source, &response, replay, checks, reviews)) return .partial;
            break :blk replay;
        } else (try freshPage(source, &wiping, &response, checks, reviews)) orelse return .partial;
        const verdict = pageVerdict(&paging, facts, checks, reviews, checks_before, reviews_before);
        if (verdict == .broken) return .partial;
        if (writablePage(cache, response.status)) |c| try c.put(allocator, key, pageValidator(secret, &response), facts);
        valid = true;
        if (verdict == .whole) return .complete;
    }
    return .partial;
}

test "a refused reply returns its error and records a retry time only for a rate limit" {
    var retry: ?i64 = null;
    var response: struct { status: u16 = 429, retry_after: ?[]const u8 = "90", rate_reset: ?[]const u8 = "1300", rate_remaining: ?[]const u8 = null } = .{};
    try std.testing.expectError(error.RateLimited, responseStatus(&response, 1000, &retry));
    try std.testing.expectEqual(@as(?i64, 1300), retry);
    response.status = 401;
    retry = null;
    try std.testing.expectError(error.AuthenticationFailed, responseStatus(&response, 1000, &retry));
    try std.testing.expectEqual(@as(?i64, null), retry);
    response.status = 200;
    try responseStatus(&response, 1000, &retry);
    try std.testing.expectEqual(@as(?i64, null), retry);
}

test "PRW-ACTIONS optional REST and GraphQL rate limits defer only reads using their cooldown" {
    const now = 1000;
    const response: github_reply.Reply = .{ .status = 429, .retry_after = "120" };
    const reads = [_]workflow.Read{
        .{ .rest = .{ .runs = .{ .head = @splat(0), .page = 1 } } },
        .{ .rest = .{ .candidates = .{ .source_owner = "alice", .source_ref = "branch", .page = 1 } } },
        .{ .rest = .{ .exact_attempt = .{ .run = @fromBackingInt(1), .number = @fromBackingInt(1) } } },
        .{ .rollup = .{ .page = 1, .after = null } },
    };
    for (reads) |limited| {
        var optional: OptionalState = .{};
        var graphql: SourceBackoff = .{};
        optional.actionsBackoff(limited, &graphql).limited(response, now);
        for (reads) |next| {
            const backoff = optional.actionsBackoff(next, &graphql);
            try std.testing.expectEqual((limited == .rollup) != (next == .rollup), backoff.canRead(now + 119));
            try std.testing.expect(backoff.canRead(now + 120));
        }
        try std.testing.expectEqual(limited != .rollup, graphql.canRead(now));
    }
}

const Fixture = struct {
    const Mode = enum { normal, stale, partial, pages, checks_limit, oversized_page, redirected, cancelled, rate_limited, unreachable_network };
    const Response = struct {
        status: u16 = 200,
        body: []const u8,
        link: ?[]const u8 = null,
        etag: ?[]const u8 = null,
        expected_validator: ?[]const u8 = null,
        retry_after: ?[]const u8 = null,
        rate_remaining: ?[]const u8 = null,
        rate_reset: ?[]const u8 = null,
        fn deinit(_: *@This(), _: std.mem.Allocator) void {}
    };
    login: []const u8 = "alice",
    cache: ?*pressure.Cache = null,
    scripted: []const Response = &.{},
    mode: Mode,
    full_page: []const u8,
    check_pages: []const []const u8 = &.{},
    pull_body: ?[]const u8 = null,
    links: [3]?[]const u8 = @splat(null),
    pr_calls: usize = 0,
    review_calls: usize = 0,
    check_calls: usize = 0,
    fn acquireOptional(_: *Fixture) bool {
        return true;
    }

    fn readGraphql(_: *Fixture, comptime _: bool, _: std.mem.Allocator, _: std.Io, _: *const transport.Secret, _: transport.GraphqlRequest, _: transport.Deadline, _: transport.Cancel, _: []const u8) !Response {
        @panic("legacy REST fixture does not advertise a merge queue target");
    }

    fn get(self: *Fixture, comptime _: bool, _: std.mem.Allocator, _: std.Io, _: *const transport.Secret, endpoint: transport.Endpoint, _: transport.Deadline, _: transport.Cancel, _: []const u8, validator: ?[]const u8) anyerror!Response {
        if (self.scripted.len != 0) {
            const response = self.scripted[0];
            self.scripted = self.scripted[1..];
            if (response.expected_validator) |expected| {
                try std.testing.expectEqualStrings(expected, validator orelse return error.MissingValidator);
            } else try std.testing.expect(validator == null);
            return response;
        }
        const pr_a = "{\"head\":{\"sha\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"},\"state\":\"open\",\"draft\":false,\"merged_at\":null,\"requested_reviewers\":[],\"requested_teams\":[]}";
        const pr_b = "{\"head\":{\"sha\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"},\"state\":\"open\",\"draft\":false,\"merged_at\":null,\"requested_reviewers\":[],\"requested_teams\":[]}";
        return switch (endpoint) {
            .identity => .{ .body = "{\"login\":\"Alice\"}" },
            .pr => blk: {
                self.pr_calls += 1;
                break :blk .{ .body = if (self.mode == .stale and self.pr_calls == 2) pr_b else self.pull_body orelse pr_a };
            },
            .check_runs => |request| blk: {
                self.check_calls += 1;
                if (self.mode == .cancelled) return error.Cancelled;
                if (self.mode == .unreachable_network) return error.RequestFailed;
                if (self.mode == .rate_limited) break :blk .{ .status = 429, .body = "", .retry_after = "30" };
                if (self.mode == .checks_limit) break :blk .{
                    .body = self.check_pages[request.page - 1],
                    .link = if (request.page == self.check_pages.len) self.links[0] else null,
                };
                if (self.mode == .oversized_page) break :blk .{ .body = self.check_pages[self.check_pages.len - 1] };
                break :blk .{ .body = "{\"total_count\":0,\"check_runs\":[]}", .link = self.links[0] };
            },
            .status => .{ .body = if (self.mode == .partial) "{\"sha\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"total_count\":1,\"statuses\":[]}" else "{\"sha\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"total_count\":0,\"statuses\":[]}", .link = self.links[1] },
            .reviews => blk: {
                self.review_calls += 1;
                if (self.mode == .redirected) break :blk .{ .status = 302, .body = "" };
                if (self.mode == .pages) break :blk .{ .body = self.full_page };
                break :blk .{ .body = "[]", .link = self.links[2] };
            },
        };
    }
};

const CheckPage = enum { exact, changed, duplicate, wrong_head };

fn checkPage(allocator: std.mem.Allocator, page: usize, count: usize, total: usize, variation: CheckPage) ![]const u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try output.writer.print("{{\"total_count\":{d},\"check_runs\":[", .{total});
    for (0..count) |index| {
        if (index > 0) try output.writer.writeByte(',');
        const last = index == count - 1;
        const head = if (last and variation == .wrong_head) "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" else "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
        const id = if (last and variation == .duplicate) 1 else page * watch.observation_page_size + index + 1;
        const conclusion = if (last and variation == .changed) "failure" else "success";
        try output.writer.print("{{\"head_sha\":\"{s}\",\"id\":{d},\"app\":{{\"id\":7}},\"check_suite\":{{\"id\":1}},\"name\":\"ci\",\"status\":\"completed\",\"conclusion\":\"{s}\"}}", .{ head, id, conclusion });
    }
    try output.writer.writeAll("]}");
    return output.toOwnedSlice();
}

test "conditional pull facts keep live rate headers and invalidate malformed or reflected refreshes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var usage: std.atomic.Value(u64) = .init(0);
    var pool = try Pool.open(io, tmp.dir, 1, .{ .used = &usage, .limit = 4096 });
    defer pool.deinit();
    const file = pool.file(.pages);
    var cache: pressure.Cache = .{ .file = file };
    defer cache.deinit(a);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const pr: watch.PrKey = .{ .owner = "org", .repo = "repo", .number = 1 };
    const secret: transport.Secret = .{ .bytes = @constCast("watch-token") };
    const deadline = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    var cancelled: std.atomic.Value(bool) = .init(false);
    var sets: watch.MetadataSets = undefined;
    var retry: ?i64 = null;
    const head = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const start = "{\"head\":{\"sha\":\"" ++ head ++ "\",\"repo\":{\"id\":8,\"owner\":{\"login\":\"workflow-owner-sentinel\"}},\"ref\":\"";
    const end = "\"},\"base\":{\"repo\":{\"id\":7}},\"number\":1,\"state\":\"open\",\"draft\":false,\"merged_at\":null,\"requested_reviewers\":[],\"requested_teams\":[],\"labels\":[{\"id\":9}]}";
    const body = start ++ "workflow-ref-sentinel" ++ end;
    const tag = "\"pull\"";
    var fixture: Fixture = .{ .mode = .normal, .full_page = "", .cache = &cache, .scripted = &.{
        .{ .body = body, .etag = tag },
        .{ .status = 304, .body = "", .expected_validator = tag, .rate_remaining = "0", .retry_after = "120" },
        .{ .status = 304, .body = "" },
        .{ .body = "{", .etag = tag, .expected_validator = tag },
        .{ .body = body, .etag = tag },
        .{ .body = start ++ "watch-\\u0074oken" ++ end, .etag = tag, .expected_validator = tag },
        .{ .status = 304, .body = "" },
        .{ .body = start ++ @as([1025]u8, @splat('x')) ++ end, .etag = tag },
        .{ .status = 304, .body = "" },
    } };
    const origin = "http://127.0.0.1:8000";
    const first = try readPull(false, &fixture, a, scratch.allocator(), io, &secret, pr, deadline, &cancelled, origin, &sets, &retry);
    try std.testing.expect(first.cooldown == null);
    const disk = try a.alloc(u8, @intCast(file.length));
    defer a.free(disk);
    try file.readAt(0, disk);
    try std.testing.expect(disk.len != 0);
    try std.testing.expect(std.mem.indexOf(u8, disk, "workflow-ref-sentinel") == null);
    try std.testing.expect(std.mem.indexOf(u8, disk, "workflow-owner-sentinel") == null);
    const replay = try readPull(false, &fixture, a, scratch.allocator(), io, &secret, pr, deadline, &cancelled, origin, &sets, &retry);
    try std.testing.expectEqualDeep(first.facts, replay.facts);
    try std.testing.expectEqualStrings("workflow-ref-sentinel", replay.workflow_pull.?.head.ref);
    try std.testing.expectEqualStrings("workflow-owner-sentinel", replay.workflow_pull.?.head.repo.owner.login);
    try std.testing.expectEqualSlices(u64, &.{9}, replay.facts.metadata.labels.?);
    try std.testing.expect(replay.cooldown != null);
    const Runs = struct {
        scratch: std.mem.Allocator,
        const Reply = struct { value: std.json.Value, link: ?[]const u8 = null };

        pub fn read(self: @This(), request: workflow.Read) !?Reply {
            try std.testing.expect(request == .rest and request.rest == .runs);
            const run =
                "{\"total_count\":1,\"workflow_runs\":[{\"id\":42,\"check_suite_id\":5,\"event\":\"pull_request\",\"created_at\":\"2026-11-11T12:00:00Z\"," ++
                "\"repository\":{\"id\":7},\"head_repository\":{\"id\":8},\"head_branch\":\"workflow-ref-sentinel\",\"head_sha\":\"" ++ head ++ "\"," ++
                "\"pull_requests\":[{\"number\":1,\"base\":{\"repo\":{\"id\":7}},\"head\":{\"repo\":{\"id\":8},\"ref\":\"workflow-ref-sentinel\",\"sha\":\"" ++ head ++ "\"}}]," ++
                "\"run_attempt\":1,\"status\":\"in_progress\",\"conclusion\":null}]}";
            return .{ .value = try std.json.parseFromSliceLeaky(std.json.Value, self.scratch, run, .{}) };
        }
    };
    var state: workflow.State = .{};
    const tracker: watch.AttemptTracker = .{};
    const attempts = try workflow.sample(scratch.allocator(), Runs{ .scratch = scratch.allocator() }, pr, replay.facts.pull.head, replay.workflow_pull.?, &state, &tracker);
    try std.testing.expectEqual(.complete, attempts.coverage);
    try std.testing.expectEqual(@as(usize, 1), attempts.current.len);
    try std.testing.expectEqual(@as(u64, 42), @backingInt(attempts.current[0].key.run));
    try std.testing.expectError(error.InvalidResponse, readPull(false, &fixture, a, scratch.allocator(), io, &secret, pr, deadline, &cancelled, "http://127.0.0.1:8001", &sets, &retry));
    try std.testing.expectError(error.InvalidResponse, readPull(false, &fixture, a, scratch.allocator(), io, &secret, pr, deadline, &cancelled, origin, &sets, &retry));
    _ = try readPull(false, &fixture, a, scratch.allocator(), io, &secret, pr, deadline, &cancelled, origin, &sets, &retry);
    const reflected_read = try readPull(false, &fixture, a, scratch.allocator(), io, &secret, pr, deadline, &cancelled, origin, &sets, &retry);
    try std.testing.expectEqualStrings("watch-token", reflected_read.workflow_pull.?.head.ref);
    try std.testing.expectError(error.InvalidResponse, readPull(false, &fixture, a, scratch.allocator(), io, &secret, pr, deadline, &cancelled, origin, &sets, &retry));
    const oversized = try readPull(false, &fixture, a, scratch.allocator(), io, &secret, pr, deadline, &cancelled, origin, &sets, &retry);
    try std.testing.expectEqual(@as(usize, 1025), oversized.workflow_pull.?.head.ref.len);
    try std.testing.expectError(error.InvalidResponse, readPull(false, &fixture, a, scratch.allocator(), io, &secret, pr, deadline, &cancelled, origin, &sets, &retry));
    try std.testing.expectEqualStrings("workflow-ref-sentinel", replay.workflow_pull.?.head.ref);
    try std.testing.expectEqualStrings("workflow-owner-sentinel", replay.workflow_pull.?.head.repo.owner.login);
    try std.testing.expectEqual(@as(usize, 0), fixture.scripted.len);
}

test "conditional page replay preserves rows and discards invalid continuations" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var usage: std.atomic.Value(u64) = .init(0);
    var pool = try Pool.open(io, tmp.dir, 1, .{ .used = &usage, .limit = 64 * 1024 });
    defer pool.deinit();
    const file = pool.file(.pages);
    var cache: pressure.Cache = .{ .file = file };
    defer cache.deinit(a);
    const pr: watch.PrKey = .{ .owner = "org", .repo = "repo", .number = 1 };
    const secret: transport.Secret = .{ .bytes = &.{} };
    const head = @import("github_workflow_attempt.zig").sha("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa") catch unreachable;
    const deadline = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    var cancelled: std.atomic.Value(bool) = .init(false);
    const first = try checkPage(a, 0, watch.observation_page_size, 101, .exact);
    defer a.free(first);
    const second = try checkPage(a, 1, 1, 101, .exact);
    defer a.free(second);
    const next = "<https://api.github.com/repositories/7/commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/check-runs?per_page=100&filter=all&page=2>; rel=\"next\"";
    const tag = "\"checks\"";
    var fixture: Fixture = .{ .mode = .normal, .full_page = "", .cache = &cache, .scripted = &.{
        .{ .body = first, .link = next, .etag = tag },
        .{ .body = second, .etag = tag },
        .{ .status = 304, .body = "", .expected_validator = tag },
        .{ .status = 304, .body = "", .expected_validator = tag },
        .{ .status = 304, .body = "", .expected_validator = tag },
        .{ .body = second, .link = next, .etag = tag, .expected_validator = tag },
        .{ .status = 304, .body = "", .expected_validator = tag },
        .{ .body = second },
        .{ .status = 304, .body = "", .expected_validator = tag },
        .{ .body = first, .link = next },
        .{ .body = second },
    } };
    const origin = "http://127.0.0.1:8000";
    for ([_]watch.Coverage{ .complete, .complete, .partial, .complete }) |expected| {
        var check_buffer: [101]watch.ObservedCheck = undefined;
        var checks: parse.Checks = .{ .items = &check_buffer };
        var reviews: parse.Reviews = .{ .items = &.{} };
        var retry: ?i64 = null;
        const coverage = try pages(false, &fixture, a, io, &secret, pr, head, 7, deadline, &cancelled, origin, &retry, .runs, &checks, &reviews);
        try std.testing.expectEqual(expected, coverage);
        try std.testing.expectEqual(@as(usize, if (expected == .complete) 101 else 100), checks.len);
        for (checks.items[0..checks.len], 1..) |item, id| try std.testing.expectEqual(id, item.id);
    }
    try file.truncate(0);
    var check_buffer: [101]watch.ObservedCheck = undefined;
    var checks: parse.Checks = .{ .items = &check_buffer };
    var reviews: parse.Reviews = .{ .items = &.{} };
    var retry: ?i64 = null;
    try std.testing.expectError(error.RequestFailed, pages(false, &fixture, a, io, &secret, pr, head, 7, deadline, &cancelled, origin, &retry, .runs, &checks, &reviews));
    try std.testing.expectEqual(@as(usize, 0), checks.len);
    try std.testing.expectEqual(.complete, try pages(false, &fixture, a, io, &secret, pr, head, 7, deadline, &cancelled, origin, &retry, .runs, &checks, &reviews));
    try std.testing.expectEqual(@as(usize, 0), fixture.scripted.len);
}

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
    const total = watch.observation_page_limit * watch.observation_page_size;
    var check_pages: [watch.observation_page_limit][]const u8 = undefined;
    var initialized: usize = 0;
    defer for (check_pages[0..initialized]) |body| allocator.free(body);
    for (&check_pages, 0..) |*body, page| {
        body.* = try checkPage(allocator, page, watch.observation_page_size, total, .exact);
        initialized += 1;
    }
    const oversized = try checkPage(allocator, 0, watch.observation_page_size + 1, watch.observation_page_size + 1, .exact);
    defer allocator.free(oversized);
    const secret: transport.Secret = .{ .bytes = &.{} };
    const pr: watch.PrKey = .{ .owner = "org", .repo = "repo", .number = 1 };
    const deadline = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    var cancelled: std.atomic.Value(bool) = .init(false);
    var metadata_sets: watch.MetadataSets = undefined;
    inline for (.{ Fixture.Mode.normal, .partial, .pages, .oversized_page, .redirected }) |mode| {
        var fixture: Fixture = .{ .mode = mode, .full_page = full.items, .check_pages = &.{oversized} };
        var retry: ?i64 = null;
        var graphql_backoff: SourceBackoff = .{};
        var result = try fetchInternal(false, &fixture, allocator, std.testing.io, &secret, "alice", pr, 1, deadline, &cancelled, "", &metadata_sets, &graphql_backoff, &retry);
        defer result.deinit(allocator);
        const runs_coverage: watch.Coverage = if (mode == .oversized_page) .partial else .complete;
        const statuses_coverage: watch.Coverage = if (mode == .partial) .partial else .complete;
        const reviews_coverage: watch.Coverage = if (mode == .pages or mode == .redirected) .partial else .complete;
        try std.testing.expectEqual(runs_coverage, result.observation.runs_coverage);
        try std.testing.expectEqual(statuses_coverage, result.observation.statuses_coverage);
        try std.testing.expectEqual(reviews_coverage, result.observation.reviews_coverage);
        if (mode == .pages) try std.testing.expectEqual(@as(usize, 10), fixture.review_calls);
        if (mode == .oversized_page) try std.testing.expectEqual(@as(usize, 1), fixture.check_calls);
    }
    var files: @import("github_watch_history.zig").TestFiles = undefined;
    try files.init();
    defer files.deinit();
    var observer = watch.Watch.init(allocator, .{}, 1, files.history());
    defer observer.deinit();
    const link_prefix = "<https://api.github.com/repos/org/repo/commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/check-runs?per_page=100&filter=all&page=";
    const next_link = link_prefix ++ "11>; rel=\"next\"";
    const cases = [_]struct {
        variation: CheckPage,
        first_total: usize = total,
        final_total: usize = total,
        final_count: usize = watch.observation_page_size,
        link: ?[]const u8 = null,
        complete: bool = false,
    }{
        .{ .variation = .exact, .complete = true },
        .{ .variation = .exact, .link = link_prefix ++ "10>; rel=\"last\"", .complete = true },
        .{ .variation = .changed, .first_total = total + 1, .final_total = total + 1 },
        .{ .variation = .changed, .first_total = total - 1, .final_total = total - 1 },
        .{ .variation = .changed, .final_total = total + 1 },
        .{ .variation = .changed, .final_count = watch.observation_page_size - 1 },
        .{ .variation = .changed, .link = next_link },
        .{ .variation = .changed, .link = link_prefix ++ "11>; rel=\"last\"" },
        .{ .variation = .changed, .link = link_prefix ++ "9>; rel=\"last\"" },
        .{ .variation = .duplicate },
        .{ .variation = .wrong_head },
        .{ .variation = .changed, .link = "<https://invalid.example/?page=11>; rel=\"prev\"" },
        .{ .variation = .changed, .link = link_prefix ++ "9>; rel=\"prev\"", .complete = true },
    };
    for (cases) |case| {
        var bodies = check_pages;
        var replaced: usize = 0;
        defer for (bodies[0..replaced]) |body| allocator.free(body);
        if (case.first_total != total) for (bodies[0 .. bodies.len - 1], 0..) |*body, page| {
            body.* = try checkPage(allocator, page, watch.observation_page_size, case.first_total, .exact);
            replaced += 1;
        };
        const last = try checkPage(allocator, bodies.len - 1, case.final_count, case.final_total, case.variation);
        defer allocator.free(last);
        bodies[bodies.len - 1] = last;
        var fixture: Fixture = .{ .mode = .checks_limit, .full_page = full.items, .check_pages = &bodies, .links = .{ case.link, null, null } };
        var retry: ?i64 = null;
        var graphql_backoff: SourceBackoff = .{};
        var result = try fetchInternal(false, &fixture, allocator, std.testing.io, &secret, "alice", pr, 1, deadline, &cancelled, "", &metadata_sets, &graphql_backoff, &retry);
        defer result.deinit(allocator);
        try std.testing.expectEqual(@as(usize, watch.observation_page_limit), fixture.check_calls);
        try std.testing.expectEqual(if (case.complete) watch.Coverage.complete else .partial, result.observation.runs_coverage);
        const decision = observer.step(.{ .observed = .{ .observation = result.observation, .seen_at = 1, .remaining_ms = 60_000 } });
        if (case.variation == .changed and case.complete) {
            try std.testing.expect(decision == .report and decision.report.detail == .check_changed);
            const event = decision.report.detail.check_changed;
            try std.testing.expectEqual(@as(u64, total), event.check.id);
            try std.testing.expectEqualDeep(watch.CheckState{ .check_run = .{ .completed = .failure } }, event.check.state);
            try std.testing.expectEqualDeep(@as(?watch.CheckState, .{ .check_run = .{ .completed = .success } }), event.previous);
        } else try std.testing.expectEqual(.wait_ms, std.meta.activeTag(decision));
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
        var graphql_backoff: SourceBackoff = .{};
        try std.testing.expectError(expected, fetchInternal(false, &fixture, allocator, std.testing.io, &secret, "alice", pr, 1, deadline, &cancelled, "", &metadata_sets, &graphql_backoff, &retry));
        if (mode == .rate_limited) try std.testing.expect(retry != null);
    }
}

test "PRW-6 mandatory pagination trusts a numeric repository only from the requested pull" {
    const a = std.testing.allocator;
    const pr: watch.PrKey = .{ .owner = "org", .repo = "repo", .number = 1 };
    const secret: transport.Secret = .{ .bytes = &.{} };
    const deadline = std.Io.Timestamp.fromNanoseconds(0).withClock(.awake);
    var cancelled: std.atomic.Value(bool) = .init(false);
    var metadata_sets: watch.MetadataSets = undefined;
    var graphql_backoff: SourceBackoff = .{};
    const common = "\"head\":{\"sha\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"},\"state\":\"open\",\"draft\":false,\"merged_at\":null,\"requested_reviewers\":[],\"requested_teams\":[]";
    const checked = "{\"number\":1,\"base\":{\"repo\":{\"id\":10}}," ++ common ++ "}";
    const cases = [_]struct { body: []const u8, repository: []const u8, relation: []const u8 = "last", complete: bool }{
        .{ .body = checked, .repository = "/repositories/10", .complete = true },
        .{ .body = checked, .repository = "/repositories/10", .relation = "next", .complete = false },
        .{ .body = checked, .repository = "/repositories/20", .complete = false },
        .{ .body = "{\"number\":2,\"base\":{\"repo\":{\"id\":10}}," ++ common ++ "}", .repository = "/repositories/10", .complete = false },
        .{ .body = "{\"number\":1,\"base\":{\"repo\":{\"id\":0}}," ++ common ++ "}", .repository = "/repositories/0", .complete = false },
        .{ .body = "{" ++ common ++ "}", .repository = "/repos/Org/RePo", .complete = true },
    };
    for (cases) |case| {
        var fixture: Fixture = .{ .mode = .normal, .full_page = "[]", .pull_body = case.body };
        const targets = [_][]const u8{
            "/commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/check-runs?filter=all&per_page=100&page=1",
            "/commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/status?per_page=100&page=1",
            "/pulls/1/reviews?per_page=100&page=1",
        };
        var buffers: [targets.len][256]u8 = undefined;
        for (targets, &buffers, &fixture.links) |target, *buffer, *link| {
            link.* = try std.fmt.bufPrint(buffer, "<https://api.github.com{s}{s}>; rel=\"{s}\"", .{ case.repository, target, case.relation });
        }
        var retry: ?i64 = null;
        var result = try fetchInternal(false, &fixture, a, std.testing.io, &secret, "alice", pr, 1, deadline, &cancelled, "", &metadata_sets, &graphql_backoff, &retry);
        defer result.deinit(a);
        const expected: watch.Coverage = if (case.complete) .complete else .partial;
        try std.testing.expectEqual(expected, result.observation.runs_coverage);
        try std.testing.expectEqual(expected, result.observation.statuses_coverage);
        try std.testing.expectEqual(expected, result.observation.reviews_coverage);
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
    const actions_path = "/repos/org/repo/actions/runs?event=pull_request&head_sha=" ++ head ++ "&per_page=100&page=1";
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
        actions: bool = false,
        terminal_discussion: bool = false,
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
            const terminal_discussion = self.case.terminal_discussion and !self.case.deferred_queue;
            const actions = self.case.actions and index == 6 + 2 * @as(usize, @intFromBool(terminal_discussion));
            const path = if (actions) actions_path else if (terminal_discussion and index == 7) "/graphql" else if (index < ordered.len) ordered[index] else "";
            if (!std.mem.eql(u8, stream.path.items, path) or
                !std.mem.eql(u8, stream.authorization.items, "Bearer bound-watch-credential") or
                !std.mem.eql(u8, stream.method.items, if (index >= 6 and !actions) "POST" else "GET"))
            {
                self.agrees = false;
                return peer.respond(stream, 404, "{}");
            }
            if (actions) return peer.respond(stream, 200, "{\"total_count\":0,\"workflow_runs\":[]}");
            if (index == 6 and terminal_discussion) return peer.respond(stream, 200, "{\"data\":{\"repository\":{\"pullRequest\":{\"__typename\":\"PullRequest\",\"id\":\"PR_fixture\",\"headRefOid\":\"" ++ head ++ "\"}}}}");
            const metadata_with_base = ",\"draft\":false,\"requested_reviewers\":[],\"requested_teams\":[],\"mergeable\":true,\"base\":{\"repo\":{\"id\":7},\"ref\":\"main\",\"sha\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"}}";
            const actions_pull = "{\"number\":1,\"head\":{\"sha\":\"" ++ head ++ "\",\"ref\":\"topic\",\"repo\":{\"id\":8,\"owner\":{\"login\":\"alice\"}}},";
            const pull = "{\"head\":{\"sha\":\"" ++ head ++ "\"},";
            const open_prefix = pull ++ "\"state\":\"open\",\"merged_at\":null";
            const open_pull = if (self.case.base_missing) open_prefix ++ ",\"draft\":false,\"requested_reviewers\":[],\"requested_teams\":[],\"mergeable\":true}" else open_prefix ++ metadata_with_base;
            if (index == 7 and terminal_discussion) return peer.respond(stream, 200, "{}");
            if (index == 6) return peer.respond(stream, self.case.status, self.case.queue_json);
            const body = switch (index) {
                0 => "{\"login\":\"Alice\"}",
                1 => open_pull,
                2 => "{\"total_count\":0,\"check_runs\":[]}",
                3 => "{\"sha\":\"" ++ head ++ "\",\"total_count\":0,\"statuses\":[]}",
                4 => "[]",
                5 => if (self.case.actions) actions_pull ++ "\"state\":\"closed\",\"merged_at\":\"yes\"" ++ metadata_with_base else if (self.case.terminal) pull ++ "\"state\":\"closed\",\"merged_at\":\"yes\"" ++ metadata_with_base else open_pull,
                else => unreachable,
            };
            if (index == 1 and self.case.cached_rest) return peer.respondHeaders(stream, 200, body, &.{.{ .name = "etag", .value = "\"first-pull\"" }});
            if (index == 5 and self.case.rest_exhausted) return peer.respondHeaders(stream, if (self.case.cached_rest) 304 else 200, if (self.case.cached_rest) "" else body, &.{
                .{ .name = "x-ratelimit-remaining", .value = "0" },
                .{ .name = "retry-after", .value = "120" },
            });
            peer.respond(stream, 200, body);
        }

        fn read(self: *@This(), origin: []const u8, deadline: transport.Deadline, cancelled: *std.atomic.Value(bool), metadata: *watch.MetadataSets, backoff: *SourceBackoff, retry: *?i64) anyerror!Result {
            defer self.done.store(true, .release);
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var usage: std.atomic.Value(u64) = .init(0);
            var pool = try Pool.open(io, tmp.dir, 1, .{ .used = &usage, .limit = 4096 });
            defer pool.deinit();
            const file = pool.file(.pages);
            var cache: pressure.Cache = .{ .file = file };
            defer cache.deinit(allocator);
            var token = "bound-watch-credential".*;
            const secret: transport.Secret = .{ .bytes = &token };
            const budget: Budget = .{ .context = self, .acquire = allow, .acquireOptional = allow };
            var optional: OptionalState = .{};
            const tracker: watch.AttemptTracker = .{};
            return fetchForTest(allocator, io, &secret, "alice", .{ .owner = "org", .repo = "repo", .number = 1 }, 1, deadline, cancelled, origin, &cache, &budget, metadata, &optional, if (self.case.terminal_discussion) .include_terminal else .open_only, &tracker, backoff, retry);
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
        .{ .requests = 9, .acquires = 9, .grants = 9, .terminal = true, .terminal_discussion = true, .actions = true },
        .{ .requests = 7, .acquires = 7, .terminal = true, .terminal_discussion = true, .deferred_queue = true, .actions = true },
        .{ .requests = 7, .acquires = 7, .terminal = true, .actions = true },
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
        var backoff: SourceBackoff = .{ .retry_at = if (case.deferred_queue) std.math.maxInt(i64) else null };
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
        try std.testing.expectEqual(case.terminal_discussion and !case.deferred_queue, observed.observation.discussion_samples.len > 0);
        try std.testing.expectEqual(if (case.actions) watch.Coverage.complete else .partial, observed.observation.attempts.coverage);
        try std.testing.expectEqual(case.rate_hint or case.deferred_queue, backoff.retry_at != null);
    }
}

test "PRW-5 normalized check reruns publish a typed disk-history transition" {
    const a = std.testing.allocator;
    const head: watch.Digest = @splat(0xaa);
    var files: @import("github_watch_history.zig").TestFiles = undefined;
    try files.init();
    defer files.deinit();
    var watcher = watch.Watch.init(a, .{}, 0, files.history());
    defer watcher.deinit();

    var rows: [2]watch.ObservedCheck = undefined;
    var checks: parse.Checks = .{ .items = &rows };
    var observed: watch.Watch.Event = .{ .observed = .{ .seen_at = 0, .remaining_ms = 60_000, .observation = .{
        .observed_at = 0,
        .head_before = head,
        .head_after = head,
        .lifecycle = .open,
        .checks = &.{},
        .runs_coverage = .complete,
        .statuses_coverage = .complete,
        .reviews = &.{},
        .reviews_coverage = .complete,
        .review_requested = false,
    } } };
    for ([_][]const u8{ "failure", "success" }, 1..) |conclusion, run_id| {
        const body = try std.fmt.allocPrint(a, "{{\"total_count\":1,\"check_runs\":[{{\"head_sha\":\"{x}\",\"id\":{d},\"app\":{{\"id\":7}},\"name\":\"ci\",\"status\":\"completed\",\"conclusion\":\"{s}\"}}]}}", .{ &head, run_id, conclusion });
        defer a.free(body);
        const doc = try std.json.parseFromSlice(std.json.Value, a, body, .{});
        defer doc.deinit();
        _ = try parse.checks(doc.value, head, &checks);
        observed.observed.observation.checks = rows[0..checks.len];
        const decision = watcher.step(observed);
        if (run_id == 1) {
            try std.testing.expect(decision == .wait_ms);
        } else {
            const change = decision.report.detail.check_changed;
            try std.testing.expectEqual(2, change.check.id);
            try std.testing.expectEqual(watch.RunConclusion.success, change.check.state.check_run.completed);
            try std.testing.expectEqual(null, change.previous);
        }
    }
}
