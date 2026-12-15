const std = @import("std");
const ci = @import("github_ci.zig");
const decode = @import("github_pages.zig").decode;
const workflow = @import("github_workflow_attempt.zig");
const poll = @import("github_workflow_poll.zig");
const watch = @import("github_pr_watch.zig");
const transport = @import("github_transport.zig");
const Target = @import("github_target.zig").Target;
const Observation = @import("github_sample.zig").Observation;
const Value = std.json.Value;
const Text = []const u8;
const Allocator = std.mem.Allocator;
const invalid = error.InvalidResponse;
const Source = enum { check_run, status, workflow_run, workflow_job };
const page_size = watch.observation_page_size;

const Scope = struct {
    sha: Text,
    pull: ?Value = null,

    fn resolve(a: Allocator, client: anytype, target: Target) !Scope {
        switch (target.subject) {
            .commit => |sha| return .{ .sha = sha },
            .pull_request => |number| {
                const pull = try ci.read(a, client, target, "pulls/{d}", .{number});
                if (try ci.id(pull, "number") != number) return invalid;
                return .{ .sha = (try ci.text(try ci.field(pull, "head"), "sha", false)).string, .pull = pull };
            },
            else => return error.UnsupportedTarget,
        }
    }

    fn requireHead(self: Scope, value: Value, key: Text) !void {
        if (!std.ascii.eqlIgnoreCase(self.sha, (try ci.text(value, key, false)).string)) return error.ObservationGap;
    }
};

const Key = workflow.Attempt.Key;

fn RunReader(comptime Client: type) type {
    return struct {
        arena: Allocator,
        client: Client,
        pr: watch.PrKey,
        current: std.AutoHashMapUnmanaged(u64, Value) = .empty,
        exact: std.AutoHashMapUnmanaged(Key, ?Observation) = .empty,

        const Reply = struct { value: Value, link: ?Text };

        pub fn read(self: *@This(), request: poll.Read) !?Reply {
            if (request == .rest and request.rest == .exact_attempt) try self.exact.put(self.arena, request.rest.exact_attempt, null);
            return self.fetch(request) catch |err| {
                if (request == .rest and request.rest == .runs) return err;
                if (ci.retryExact(err)) return null;
                return err;
            };
        }

        fn fetch(self: *@This(), request: poll.Read) anyerror!Reply {
            const a = self.arena;
            var response: transport.Response = switch (request) {
                .rest => |rest| try self.client.get(a, .{ .resource = try rest.path(a, self.pr) }),
                .rollup => |rollup| try self.client.graphql(a, .{ .workflow_rollup = .{ .pr = self.pr, .rollup = rollup } }),
            };
            defer response.deinit(a);
            const value = try decode(Value, a, response);
            if (request == .rest) switch (request.rest) {
                .runs => {
                    const runs = try ci.field(value, "workflow_runs");
                    if (runs != .array) return invalid;
                    for (runs.array.items) |row| try self.current.put(a, try ci.id(row, "id"), row);
                },
                .exact_attempt => |key| try self.exact.put(a, key, try ci.observation(a, .workflow_run, value, false)),
                .candidates => {},
            };
            return .{ .value = value, .link = if (response.link) |header| try a.dupe(u8, header) else null };
        }
    };
}

fn pullRuns(a: Allocator, client: anytype, target: Target, scope: Scope, head: workflow.Digest, previous: ?[]const Observation) ![]const Observation {
    const pull = try poll.pullFromJson(a, scope.pull.?) orelse return invalid;
    const pr = watch.PrKey{ .owner = target.owner, .repo = target.repo, .number = pull.number };
    const state = try a.create(poll.State);
    state.init();
    if (client.workflow_state) |saved| try state.restore(saved);
    state.selectHead(head);
    const tracker = try a.create(watch.AttemptTracker);
    tracker.seedHead(head);
    var prior: std.AutoHashMapUnmanaged(Key, Observation) = .empty;
    for (previous orelse &.{}) |old| {
        const row = try ci.field(old.payload, "workflow_run");
        if (!std.ascii.eqlIgnoreCase((try ci.text(row, "head_sha", false)).string, scope.sha)) continue;
        const attempt = try ci.attemptOf(old);
        if (tracker.len == tracker.entries.len) return error.ObservationLimit;
        tracker.entries[tracker.len] = attempt;
        tracker.len += 1;
        try prior.put(a, attempt.key, old);
    }
    var reader = RunReader(@TypeOf(client)){ .arena = a, .client = client, .pr = pr };
    const sample = try poll.sample(a, &reader, pr, head, pull, state, tracker);
    if (sample.coverage != .complete) return error.ObservationGap;
    var results: std.ArrayList(Observation) = .empty;
    for (sample.exact) |attempt| {
        _ = prior.remove(attempt.key);
        try results.append(a, reader.exact.get(attempt.key).?.?);
    }
    const due = try tracker.dueKeys(head, .complete, sample.current, try a.alloc(Key, tracker.len));
    for (due) |key| {
        const old = prior.get(key) orelse continue;
        const proof = state.identity(key.run) orelse continue;
        if (proof.isRevoked()) continue;
        var retained = old;
        retained.workflow_pending = old.workflow_pending or reader.exact.contains(key);
        try results.append(a, retained);
    }
    for (sample.current) |attempt| {
        const row = reader.current.get(@backingInt(attempt.key.run)).?;
        try results.append(a, try ci.observation(a, .workflow_run, row, false));
    }
    if (sample.attribution_incomplete) {
        if (results.items.len == 0) return error.ObservationGap;
        results.items[0].workflow_pending = true;
    }
    client.workflow_state = state.checkpoint();
    return results.items;
}

fn status(a: Allocator, row: Value, sha: Text) !Observation {
    const identifier = try ci.id(row, "id");
    var payload: Value = .{ .object = .empty };
    try payload.object.put(a, "event", .{ .string = "status" });
    try payload.object.put(a, "id", try ci.field(row, "id"));
    try payload.object.put(a, "sha", .{ .string = sha });
    try payload.object.put(a, "state", try ci.text(row, "state", false));
    try payload.object.put(a, "context", try ci.text(row, "context", false));
    if (row.object.contains("target_url")) try payload.object.put(a, "target_url", try ci.text(row, "target_url", true));
    return .{ .identity = try std.fmt.allocPrint(a, "status/{d}", .{identifier}), .payload = payload };
}

pub fn observe(arena: Allocator, client: anytype, target: Target, event: Text, previous: ?[]const Observation) ![]const Observation {
    const source = std.meta.stringToEnum(Source, event) orelse return error.UnsupportedEvent;
    const scope = try Scope.resolve(arena, client, target);
    const head = try workflow.sha(scope.sha);
    const is_run = source == .workflow_run or source == .workflow_job;
    if (is_run and scope.pull != null) {
        const runs = try pullRuns(arena, client, target, scope, head, previous);
        if (source == .workflow_job) return ci.jobSamples(arena, client, target, runs, previous);
        return runs;
    }
    var results: std.ArrayList(Observation) = .empty;
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var total: ?u64 = null;
    for (1..watch.observation_page_limit + 1) |page| {
        const args = .{ scope.sha, page_size, page };
        const root = switch (source) {
            .check_run => try ci.read(arena, client, target, "commits/{s}/check-runs?per_page={d}&page={d}&filter=all", args),
            .status => try ci.read(arena, client, target, "commits/{s}/status?per_page={d}&page={d}", args),
            .workflow_run, .workflow_job => try ci.read(arena, client, target, "actions/runs?head_sha={s}&per_page={d}&page={d}", args),
        };
        const count = try ci.number(root, "total_count");
        if (count > page_size * watch.observation_page_limit) return error.ObservationLimit;
        if (total != null and total.? != count) return error.ObservationGap;
        total = count;
        const key: Text = switch (source) {
            .check_run => "check_runs",
            .status => "statuses",
            .workflow_run, .workflow_job => "workflow_runs",
        };
        if (source == .status) try scope.requireHead(root, "sha");
        const remaining = count - (page - 1) * page_size;
        for (try ci.rows(root, key, remaining)) |row| {
            if ((try seen.getOrPut(arena, try ci.id(row, "id"))).found_existing) return error.ObservationGap;
            if (source != .status) try scope.requireHead(row, "head_sha");
            try results.append(arena, switch (source) {
                .status => try status(arena, row, scope.sha),
                .check_run => try ci.observation(arena, .check_run, row, false),
                .workflow_run, .workflow_job => try ci.observation(arena, .workflow_run, row, false),
            });
        }
        if (remaining <= page_size) break;
    }
    if (is_run) return ci.finishRuns(arena, client, target, results.items, previous, source == .workflow_job);
    return results.items;
}

const test_sha = "0123456789abcdef0123456789abcdef01234567";
const Fixture = struct {
    workflow_state: ?poll.Checkpoint = null,
    body: Text,
    exact: ?Text = null,
    corroborate: bool = false,
    requests: ?*usize = null,
    saved: ?*?[]const Observation = null,
    fault: ?Fault = null,

    const Fault = enum { denied, malformed, transient };

    fn unavailable(self: Fixture, a: Allocator) !transport.Response {
        return switch (self.fault.?) {
            .denied => .{ .status = 403, .body = try a.dupe(u8, "{}") },
            .malformed => .{ .status = 200, .body = try a.dupe(u8, "{") },
            .transient => error.RequestFailed,
        };
    }

    pub fn rememberRuns(self: Fixture, runs: []const Observation) void {
        self.saved.?.* = runs;
    }

    pub fn get(self: Fixture, a: Allocator, endpoint: transport.Endpoint) !transport.Response {
        const pull =
            \\{"number":3,"base":{"repo":{"id":10}},"head":{"sha":"0123456789abcdef0123456789abcdef01234567","ref":"topic","repo":{"id":20,"owner":{"login":"fork"}}}}
        ;
        const path = endpoint.resource;
        if (self.fault != null and self.corroborate and std.mem.startsWith(u8, path, "/repos/a/b/pulls?")) return self.unavailable(a);
        const bytes = if (std.mem.eql(u8, path, "/repos/a/b/pulls/3"))
            pull
        else if (std.mem.startsWith(u8, path, "/repos/a/b/pulls?"))
            "[{\"created_at\":\"2026-11-10T12:00:00Z\"," ++ pull[1..] ++ "]"
        else if (std.mem.endsWith(u8, path, "/attempts/1")) blk: {
            if (self.requests) |count| count.* += 1;
            break :blk self.exact orelse return error.UnexpectedExact;
        } else self.body;
        return .{ .status = 200, .body = try a.dupe(u8, bytes) };
    }

    pub fn graphql(self: Fixture, a: Allocator, _: transport.GraphqlRequest) !transport.Response {
        if (!self.corroborate and self.fault != null) return self.unavailable(a);
        if (!self.corroborate) return error.UnexpectedGraphql;
        const proof =
            \\{"data":{"repository":{"pullRequest":{"number":3,"headRefOid":"0123456789abcdef0123456789abcdef01234567","statusCheckRollup":{"commit":{"oid":"0123456789abcdef0123456789abcdef01234567"},"contexts":{"totalCount":1,"pageInfo":{"hasNextPage":false},"nodes":[{"__typename":"CheckRun","checkSuite":{"databaseId":12,"workflowRun":{"databaseId":2}}}]}}}}}}
        ;
        return .{ .status = 200, .body = try a.dupe(u8, proof) };
    }
};

fn linkedRun(comptime run: Text, comptime number: Text) Text {
    return "{\"id\":" ++ run ++
        \\,"name":"CI","event":"pull_request","run_attempt":1,"status":"completed","conclusion":"success","created_at":"2026-11-11T12:00:00Z","repository":{"id":10},"head_repository":{"id":20},"head_branch":"topic","head_sha":"0123456789abcdef0123456789abcdef01234567","html_url":"run-url","pull_requests":[{"base":{"repo":{"id":10}},"head":{"repo":{"id":20},"ref":"topic","sha":"0123456789abcdef0123456789abcdef01234567"},"number":
    ++ number ++ "}]}";
}

test "GitHub CI filters same-head runs for other PRs while a commit observes both" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const parse = @import("github_target.zig").parse;
    var saved: ?[]const Observation = null;
    var client = Fixture{ .saved = &saved, .body = comptime "{\"total_count\":2,\"workflow_runs\":[" ++ linkedRun("1", "4") ++ "," ++ linkedRun("2", "3") ++ "]}" };
    const pr = try parse("https://github.com/a/b/pull/3");
    const runs = try observe(a, &client, pr, "workflow_run", null);
    try std.testing.expectEqual(1, runs.len);
    try std.testing.expectEqualStrings("workflow_run/2/1", runs[0].identity);
    try std.testing.expect(!runs[0].terminal);
    try std.testing.expectEqual(0, (try observe(a, &client, pr, "workflow_job", null)).len);
    try std.testing.expectEqual(1, saved.?.len);
    try std.testing.expectEqualStrings(runs[0].identity, saved.?[0].identity);
    const commit = try parse("https://github.com/a/b/commit/" ++ test_sha);
    try std.testing.expectEqual(2, (try observe(a, &client, commit, "workflow_run", null)).len);
}

test "GitHub CI pins checks and statuses to the requested head" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const target = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
    var client = Fixture{ .body =
        \\{"sha":"0123456789abcdef0123456789abcdef01234567","total_count":1,"statuses":[{"id":7,"context":"lint","state":"failure","target_url":null}]}
    };
    const rows = try observe(a, &client, target, "status", null);
    try std.testing.expectEqualStrings("failure", (try ci.field(rows[0].payload, "state")).string);
    try std.testing.expectEqualStrings(test_sha, (try ci.field(rows[0].payload, "sha")).string);
    var wrong = Fixture{ .body =
        \\{"total_count":1,"check_runs":[{"id":7,"head_sha":"other"}]}
    };
    try std.testing.expectError(error.ObservationGap, observe(a, &wrong, target, "check_run", null));
}

test "GitHub CI recovers a superseded PR attempt before the rerun and only once" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const pr = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
    const first = comptime linkedRun("2", "3");
    const page = "{\"total_count\":1,\"workflow_runs\":[" ++ first ++ "]}";
    const active = try std.mem.replaceOwned(u8, a, page, "\"completed\",\"conclusion\":\"success\"", "\"in_progress\",\"conclusion\":null");
    var client: Fixture = .{ .body = active };
    const initial = try observe(a, &client, pr, "workflow_run", null);
    const original = client.workflow_state;
    const rerun = try std.mem.replaceOwned(u8, a, page, "\"run_attempt\":1", "\"run_attempt\":2");
    const failure = try std.mem.replaceOwned(u8, a, first, "success", "failure");
    client.body = rerun;
    client.exact = failure;
    const results = try observe(a, &client, pr, "workflow_run", initial);
    try std.testing.expectEqual(2, results.len);
    try std.testing.expectEqualStrings("workflow_run/2/1", results[0].identity);
    try std.testing.expectEqualStrings("failure", (try ci.text(try ci.field(results[0].payload, "workflow_run"), "conclusion", false)).string);
    try std.testing.expectEqualStrings("workflow_run/2/2", results[1].identity);
    client.exact = null;
    const next = try observe(a, &client, pr, "workflow_run", results);
    try std.testing.expectEqual(1, next.len);
    try std.testing.expectEqualStrings(results[1].identity, next[0].identity);
    for ([_]bool{ false, true }) |exact| {
        client.workflow_state = original;
        client.body = if (exact) rerun else comptime "{\"total_count\":1,\"workflow_runs\":[" ++ linkedRun("2", "4") ++ "]}";
        client.exact = if (exact) linkedRun("2", "4") else null;
        const conflicting = try observe(a, &client, pr, "workflow_run", initial);
        try std.testing.expectEqual(0, conflicting.len);
        const bytes = try std.json.Stringify.valueAlloc(a, client.workflow_state.?, .{});
        client.workflow_state = try std.json.parseFromSliceLeaky(poll.Checkpoint, a, bytes, .{});
        client.body = page;
        try std.testing.expectEqual(0, (try observe(a, &client, pr, "workflow_run", conflicting)).len);
        client.workflow_state.?.head = @as(watch.Digest, @splat(0));
        try std.testing.expectEqual(1, (try observe(a, &client, pr, "workflow_run", conflicting)).len);
    }
}

test "GitHub CI restores corroborated PR proof without requiring rollup access again" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const pr = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
    const run = comptime linkedRun("2", "3");
    const end = comptime std.mem.indexOf(u8, run, "\"pull_requests\"").?;
    const page = "{\"total_count\":1,\"workflow_runs\":[" ++ run[0..end] ++ "\"check_suite_id\":12,\"pull_requests\":[]}]}";
    const active = try std.mem.replaceOwned(u8, a, page, "\"completed\",\"conclusion\":\"success\"", "\"in_progress\",\"conclusion\":null");
    var client: Fixture = .{ .body = active, .corroborate = true };
    const initial = try observe(a, &client, pr, "workflow_run", null);
    const checkpoint = try std.json.Stringify.valueAlloc(a, initial, .{});
    const prior = try std.json.parseFromSliceLeaky([]Observation, a, checkpoint, .{});
    try std.testing.expectEqual(1, prior.len);
    const bytes = try std.json.Stringify.valueAlloc(a, client.workflow_state.?, .{});
    client = .{ .body = page, .workflow_state = try std.json.parseFromSliceLeaky(poll.Checkpoint, a, bytes, .{}) };
    const done = try observe(a, &client, pr, "workflow_run", prior);
    try std.testing.expectEqualStrings("completed", (try ci.field(done[0].payload, "action")).string);
}

test "GitHub CI incomplete exact reads preserve pending attempts without hiding current reruns" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const pr = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
    const page = comptime "{\"total_count\":4,\"workflow_runs\":[" ++ linkedRun("1", "3") ++ "," ++ linkedRun("2", "3") ++ "," ++ linkedRun("3", "3") ++ "," ++ linkedRun("4", "3") ++ "]}";
    const active = try std.mem.replaceOwned(u8, a, page, "\"completed\",\"conclusion\":\"success\"", "\"in_progress\",\"conclusion\":null");
    var client: Fixture = .{ .body = active };
    const initial = try observe(a, &client, pr, "workflow_run", null);
    const rerun = try std.mem.replaceOwned(u8, a, page, "\"run_attempt\":1", "\"run_attempt\":2");
    var requests: usize = 0;
    client.body = rerun;
    client.exact = "{}";
    client.requests = &requests;
    const first = try observe(a, &client, pr, "workflow_run", initial);
    try std.testing.expectEqual(3, requests);
    try std.testing.expectEqual(8, first.len);
    for (first, 0..) |row, i| try std.testing.expectEqual(i < 4 and i != 2, row.workflow_pending);
    const checkpoint = try std.json.Stringify.valueAlloc(a, first, .{});
    const prior = try std.json.parseFromSliceLeaky([]Observation, a, checkpoint, .{});
    client.exact = linkedRun("3", "3");
    const second = try observe(a, &client, pr, "workflow_run", prior);
    try std.testing.expectEqual(6, requests);
    try std.testing.expectEqualStrings("workflow_run/3/1", second[0].identity);
    try std.testing.expect(!second[0].workflow_pending);
    try std.testing.expectEqualStrings("completed", (try ci.field(second[0].payload, "action")).string);
    try std.testing.expectEqualStrings("workflow_run/4/2", second[7].identity);
}

test "GitHub CI unavailable rollup or candidate evidence retains explicitly linked runs" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const pr = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
    const run = comptime linkedRun("2", "3");
    const end = comptime std.mem.indexOf(u8, run, "\"pull_requests\"").?;
    const page = comptime "{\"total_count\":2,\"workflow_runs\":[" ++ linkedRun("1", "3") ++ "," ++ run[0..end] ++ "\"check_suite_id\":12,\"pull_requests\":[]}]}";
    for ([_]bool{ false, true }) |rollup_available| {
        for ([_]Fixture.Fault{ .denied, .malformed, .transient }) |fault| {
            var client: Fixture = .{ .body = page, .corroborate = rollup_available, .fault = fault };
            const rows = try observe(a, &client, pr, "workflow_run", null);
            try std.testing.expectEqual(1, rows.len);
            try std.testing.expectEqualStrings("workflow_run/1/1", rows[0].identity);
            try std.testing.expect(rows[0].workflow_pending);
        }
    }
}
