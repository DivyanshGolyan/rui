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

fn ProofReader(comptime Client: type) type {
    return struct {
        arena: Allocator,
        client: Client,
        pr: watch.PrKey,

        pub fn read(self: @This(), request: poll.Read) !?struct { value: Value, link: ?Text } {
            const a = self.arena;
            var response: transport.Response = switch (request) {
                .rest => |rest| try self.client.get(a, .{ .resource = try rest.path(a, self.pr) }),
                .rollup => |rollup| try self.client.graphql(a, .{ .workflow_rollup = .{ .pr = self.pr, .rollup = rollup } }),
            };
            defer response.deinit(a);
            return .{ .value = try decode(Value, a, response), .link = if (response.link) |header| try a.dupe(u8, header) else null };
        }
    };
}

const Attribution = struct {
    proof: poll.Proof,
    watched: workflow.Pull,
    owner: Text,

    fn init(a: Allocator, target: Target, pull: Value, head: workflow.Digest) !Attribution {
        const wire = try poll.pullFromJson(a, pull) orelse return invalid;
        return .{
            .proof = .{ .pr = .{ .owner = target.owner, .repo = target.repo, .number = wire.number } },
            .watched = .{ .key = .{ .base_repo = wire.base.repo.id, .number = wire.number }, .source_repo = wire.head.repo.id, .source_ref = wire.head.ref, .head = head },
            .owner = wire.head.repo.owner.login,
        };
    }

    fn identify(self: *Attribution, a: Allocator, client: anytype, row: Value, known: ?workflow.Identity) !?workflow.Identity {
        const run = try workflow.Run.parse(a, row) orelse return null;
        const reader = ProofReader(@TypeOf(client)){ .arena = a, .client = client, .pr = self.proof.pr };
        return switch (try self.proof.attribute(a, reader, run, self.watched, self.owner, known)) {
            .attributed => |identity| identity,
            .unavailable => error.ObservationGap,
            .rejected, .conflict => null,
        };
    }
};

const Pending = struct {
    by_run: std.AutoHashMapUnmanaged(u64, std.ArrayList(Observation)) = .empty,
    budget: usize = poll.exact_limit,

    fn init(a: Allocator, scope: Scope, previous: ?[]const Observation) !Pending {
        var pending: Pending = .{};
        for (previous orelse &.{}) |sample| {
            const row = try ci.field(sample.payload, "workflow_run");
            if (std.mem.eql(u8, (try ci.text(row, "status", false)).string, "completed")) continue;
            if (!std.ascii.eqlIgnoreCase(scope.sha, (try ci.text(row, "head_sha", false)).string)) continue;
            const entry = try pending.by_run.getOrPut(a, try ci.id(row, "id"));
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(a, sample);
        }
        return pending;
    }

    fn backfill(self: *Pending, a: Allocator, client: anytype, attribution: *Attribution, identity: workflow.Identity, current: Value, results: *std.ArrayList(Observation)) !void {
        const run = @backingInt(identity.run);
        const earlier = self.by_run.get(run) orelse return;
        const latest = try ci.id(current, "run_attempt");
        for (earlier.items) |sample| {
            const attempt = try ci.id(try ci.field(sample.payload, "workflow_run"), "run_attempt");
            if (attempt > latest) return error.ObservationGap;
            if (attempt == latest) continue;
            if (self.budget == 0) {
                try results.append(a, sample);
                continue;
            }
            self.budget -= 1;
            const reader = ProofReader(@TypeOf(client)){ .arena = a, .client = client, .pr = attribution.proof.pr };
            const key = workflow.Attempt.Key{ .run = identity.run, .number = @fromBackingInt(@as(u32, @intCast(attempt))) };
            const reply = try reader.read(.{ .rest = .{ .exact_attempt = key } }) orelse return invalid;
            const row = reply.value;
            if (try ci.id(row, "id") != run or try ci.id(row, "run_attempt") != attempt) return invalid;
            _ = try attribution.identify(a, client, row, identity) orelse return invalid;
            if (!std.mem.eql(u8, (try ci.text(row, "status", false)).string, "completed")) return error.ObservationGap;
            try results.append(a, try ci.observation(a, .workflow_run, row, false));
        }
    }
};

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
    var attribution: ?Attribution = if (is_run and scope.pull != null) try Attribution.init(arena, target, scope.pull.?, head) else null;
    var pending = if (attribution != null) try Pending.init(arena, scope, previous) else Pending{};
    var results: std.ArrayList(Observation) = .empty;
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var total: ?u64 = null;
    for (1..watch.observation_page_limit + 1) |page| {
        const args = .{ scope.sha, page_size, page };
        const root = switch (source) {
            .check_run => try ci.read(arena, client, target, "commits/{s}/check-runs?per_page={d}&page={d}&filter=all", args),
            .status => try ci.read(arena, client, target, "commits/{s}/status?per_page={d}&page={d}", args),
            .workflow_run, .workflow_job => if (scope.pull != null)
                try ci.read(arena, client, target, "actions/runs?event=pull_request&head_sha={s}&per_page={d}&page={d}", args)
            else
                try ci.read(arena, client, target, "actions/runs?head_sha={s}&per_page={d}&page={d}", args),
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
            if (attribution) |*proof| {
                const identity = try proof.identify(arena, client, row, null) orelse continue;
                try pending.backfill(arena, client, proof, identity, row, &results);
            }
            try results.append(arena, switch (source) {
                .status => try status(arena, row, scope.sha),
                .check_run => try ci.observation(arena, .check_run, row, false),
                .workflow_run, .workflow_job => try ci.observation(arena, .workflow_run, row, false),
            });
        }
        if (remaining <= page_size) break;
    }
    if (source == .workflow_job) return ci.jobSamples(arena, client, target, results.items, previous);
    return results.items;
}

const test_sha = "0123456789abcdef0123456789abcdef01234567";
const Fixture = struct {
    body: Text,
    exact: ?Text = null,
    saved: ?*?[]const Observation = null,

    pub fn rememberRuns(self: Fixture, runs: []const Observation) void {
        self.saved.?.* = runs;
    }

    pub fn get(self: Fixture, a: Allocator, endpoint: transport.Endpoint) !transport.Response {
        const pull =
            \\{"number":3,"base":{"repo":{"id":10}},"head":{"sha":"0123456789abcdef0123456789abcdef01234567","ref":"topic","repo":{"id":20,"owner":{"login":"fork"}}}}
        ;
        const path = endpoint.resource;
        const bytes = if (std.mem.eql(u8, path, "/repos/a/b/pulls/3")) pull else if (std.mem.eql(u8, path, "/repos/a/b/actions/runs/2/attempts/1")) self.exact orelse return error.UnexpectedExact else self.body;
        return .{ .status = 200, .body = try a.dupe(u8, bytes) };
    }

    pub fn graphql(_: Fixture, _: Allocator, _: transport.GraphqlRequest) !transport.Response {
        return error.UnexpectedGraphql;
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
    const client = Fixture{ .saved = &saved, .body = comptime "{\"total_count\":2,\"workflow_runs\":[" ++ linkedRun("1", "4") ++ "," ++ linkedRun("2", "3") ++ "]}" };
    const pr = try parse("https://github.com/a/b/pull/3");
    const runs = try observe(a, client, pr, "workflow_run", null);
    try std.testing.expectEqual(1, runs.len);
    try std.testing.expectEqualStrings("workflow_run/2/1", runs[0].identity);
    try std.testing.expect(!runs[0].terminal);
    try std.testing.expectEqual(0, (try observe(a, client, pr, "workflow_job", null)).len);
    try std.testing.expectEqual(1, saved.?.len);
    try std.testing.expectEqualStrings(runs[0].identity, saved.?[0].identity);
    const commit = try parse("https://github.com/a/b/commit/" ++ test_sha);
    try std.testing.expectEqual(2, (try observe(a, client, commit, "workflow_run", null)).len);
}

test "GitHub CI pins checks and statuses to the requested head" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const target = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
    const client = Fixture{ .body =
        \\{"sha":"0123456789abcdef0123456789abcdef01234567","total_count":1,"statuses":[{"id":7,"context":"lint","state":"failure","target_url":null}]}
    };
    const rows = try observe(a, client, target, "status", null);
    try std.testing.expectEqualStrings("failure", (try ci.field(rows[0].payload, "state")).string);
    try std.testing.expectEqualStrings(test_sha, (try ci.field(rows[0].payload, "sha")).string);
    const wrong = Fixture{ .body =
        \\{"total_count":1,"check_runs":[{"id":7,"head_sha":"other"}]}
    };
    try std.testing.expectError(error.ObservationGap, observe(a, wrong, target, "check_run", null));
}

test "GitHub CI recovers a superseded PR attempt before the rerun and only once" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const pr = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
    const first = comptime linkedRun("2", "3");
    const page = "{\"total_count\":1,\"workflow_runs\":[" ++ first ++ "]}";
    const active = try std.mem.replaceOwned(u8, a, page, "\"completed\",\"conclusion\":\"success\"", "\"in_progress\",\"conclusion\":null");
    const initial = try observe(a, Fixture{ .body = active }, pr, "workflow_run", null);
    const rerun = try std.mem.replaceOwned(u8, a, page, "\"run_attempt\":1", "\"run_attempt\":2");
    const failure = try std.mem.replaceOwned(u8, a, first, "success", "failure");
    const results = try observe(a, Fixture{ .body = rerun, .exact = failure }, pr, "workflow_run", initial);
    try std.testing.expectEqual(2, results.len);
    try std.testing.expectEqualStrings("workflow_run/2/1", results[0].identity);
    try std.testing.expectEqualStrings("failure", (try ci.text(try ci.field(results[0].payload, "workflow_run"), "conclusion", false)).string);
    try std.testing.expectEqualStrings("workflow_run/2/2", results[1].identity);
    const next = try observe(a, Fixture{ .body = rerun }, pr, "workflow_run", results);
    try std.testing.expectEqual(1, next.len);
    try std.testing.expectEqualStrings(results[1].identity, next[0].identity);
    try std.testing.expectError(invalid, observe(a, Fixture{ .body = rerun, .exact = linkedRun("2", "4") }, pr, "workflow_run", initial));
}
