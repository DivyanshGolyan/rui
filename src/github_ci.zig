const std = @import("std");
const Target = @import("github_target.zig").Target;
const transport = @import("github_transport.zig");
const decode = @import("github_pages.zig").decode;
const Observation = @import("github_sample.zig").Observation;
const watch = @import("github_pr_watch.zig");
const wire = @import("github_ci_wire.zig");
const workflows = @import("github_workflow_attempt.zig");
const Attempt = workflows.Attempt;
const run_reader = @import("github_workflow_reader.zig");
const poll = @import("github_workflow_poll.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Text = []const u8;
const invalid = error.InvalidResponse;
const page_size = watch.observation_page_size;

pub const Progress = struct {
    runs: ?[]const Observation = null,
    workflow_state: ?poll.Checkpoint = null,
};

fn read(arena: Allocator, client: anytype, target: Target, comptime suffix: Text, args: anytype) !Value {
    const path = try std.fmt.allocPrint(arena, "/repos/{s}/{s}/" ++ suffix, .{ target.owner, target.repo } ++ args);
    var response: transport.Response = try client.get(arena, .{ .resource = path });
    defer response.deinit(arena);
    return decode(Value, arena, response);
}

fn single(arena: Allocator, kind: wire.Kind, raw: Value, expected: u64) ![]const Observation {
    if (try wire.id(raw, "id") != expected) return invalid;
    const result = try arena.alloc(Observation, 1);
    result[0] = try wire.observation(arena, kind, raw, true);
    return result;
}

fn rows(root: Value, key: Text, expected: u64) ![]const Value {
    const list = try wire.field(root, key);
    if (list != .array or list.array.items.len != @min(page_size, expected)) return invalid;
    return list.array.items;
}

pub fn observe(arena: Allocator, client: anytype, target: Target, jobs: bool, previous_runs: ?[]const Observation, progress: *Progress) ![]const Observation {
    switch (target.subject) {
        .job => |job| {
            const raw = try read(arena, client, target, "actions/jobs/{d}", .{job.id});
            if (try wire.id(raw, "run_id") != job.run_id) return invalid;
            return single(arena, .workflow_job, raw, job.id);
        },
        .check_run => |check| return single(arena, .check_run, try read(arena, client, target, "check-runs/{d}", .{check}), check),
        .workflow_run => |run| {
            const raw = try read(arena, client, target, "actions/runs/{d}", .{run});
            const samples = try single(arena, .workflow_run, raw, run);
            return finishRuns(arena, client, target, null, samples, previous_runs, jobs, progress);
        },
        .workflow => |file| {
            const root = try read(arena, client, target, "actions/workflows/{s}/runs?per_page={d}", .{ file, page_size });
            const count = try wire.number(root, "total_count");
            const runs = try rows(root, "workflow_runs", count);
            const samples = try arena.alloc(Observation, runs.len);
            var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
            for (runs, samples) |run, *sample| {
                if ((try seen.getOrPut(arena, try wire.id(run, "id"))).found_existing) return invalid;
                sample.* = try wire.observation(arena, .workflow_run, run, false);
            }
            if (previous_runs) |previous| {
                var overlap = false;
                for (previous) |old| {
                    if (seen.contains(try wire.id(try wire.field(old.payload, "workflow_run"), "id"))) {
                        overlap = true;
                    } else if (!completed(old)) return error.ObservationGap;
                }
                if (count > page_size and !overlap) return error.ObservationGap;
            }
            return finishRuns(arena, client, target, null, samples, previous_runs, jobs, progress);
        },
        else => return error.UnsupportedTarget,
    }
}

fn attemptOf(sample: Observation) !?Attempt {
    const row = try wire.field(sample.payload, "workflow_run");
    const sequence = std.math.cast(u32, try wire.id(row, "run_attempt")) orelse return invalid;
    const key: Attempt.Key = .{ .run = @fromBackingInt(try wire.id(row, "id")), .number = @fromBackingInt(sequence) };
    const status = try wire.text(row, "status", false);
    const result = try wire.text(row, "conclusion", true);
    return Attempt.parse(key, status.string, if (result == .null) null else result.string);
}

fn attempts(a: Allocator, samples: []const Observation) ![]Attempt {
    const entries = try a.alloc(Attempt, samples.len);
    for (entries, samples) |*entry, sample| {
        entry.* = (try attemptOf(sample)) orelse return error.ObservationGap;
        entry.superseded = sample.workflow_superseded;
    }
    return entries;
}

fn finishRuns(a: Allocator, client: anytype, target: Target, head: ?workflows.Digest, current: []const Observation, previous: ?[]const Observation, jobs: bool, progress: *Progress) ![]const Observation {
    const runs = try recover(a, client, target, head, current, previous);
    if (!jobs) return runs;
    return jobSamples(a, client, target, runs, previous, progress);
}

fn retainedAttempt(prior: Observation, attempted: bool) Observation {
    var retained = prior;
    retained.workflow_superseded = true;
    retained.workflow_pending = prior.workflow_pending or attempted;
    return retained;
}

fn exactRun(a: Allocator, client: anytype, target: Target, key: Attempt.Key, prior: Observation) !?Observation {
    const raw = try read(a, client, target, "actions/runs/{d}/attempts/{d}", .{ @backingInt(key.run), @backingInt(key.number) });
    const exact = try wire.observation(a, .workflow_run, raw, false);
    if (!std.mem.eql(u8, prior.identity, exact.identity)) return invalid;
    const old = try wire.field(prior.payload, "workflow_run");
    if (!std.ascii.eqlIgnoreCase((try wire.text(old, "head_sha", false)).string, (try wire.text(raw, "head_sha", false)).string)) return invalid;
    const attempt = (try attemptOf(exact)) orelse return null;
    return if (attempt.status == .completed) exact else null;
}

fn retainPrevious(output: *std.ArrayList(Observation), tracker: *const watch.AttemptTracker, previous: []const Observation, keys: []const Attempt.Key) void {
    for (keys) |key| {
        var old = previous[tracker.position(key)];
        old.workflow_pending = false;
        old.workflow_rotation = 0;
        output.appendAssumeCapacity(old);
    }
}

fn recover(a: Allocator, client: anytype, target: Target, head: ?workflows.Digest, current: []const Observation, saved: ?[]const Observation) ![]const Observation {
    const listed = try attempts(a, current);
    const previous = saved orelse return current;
    const tracker = try watch.AttemptTracker.restore(a, head, try attempts(a, previous));
    const plan = try tracker.plan(a, head, listed);
    var output: std.ArrayList(Observation) = .initBuffer(try a.alloc(Observation, plan.due.len + plan.current.len + plan.retained.len));
    if (plan.due.len != 0) {
        var rotation = previous[0].workflow_rotation;
        var storage: [poll.exact_limit]Attempt.Key = undefined;
        const selected = poll.exactReads(plan.due, &rotation, &storage);
        for (plan.due) |key| {
            const prior = previous[tracker.position(key)];
            const attempted = key.isIn(selected);
            var exact: ?Observation = null;
            if (attempted) {
                exact = exactRun(a, client, target, key, prior) catch |err| if (run_reader.retryExact(err)) null else return err;
            }
            output.appendAssumeCapacity(exact orelse retainedAttempt(prior, attempted));
        }
        output.items[0].workflow_rotation = rotation;
    }
    for (plan.current) |i| output.appendAssumeCapacity(current[i]);
    retainPrevious(&output, &tracker, previous, plan.retained);
    return output.items;
}

fn completed(sample: Observation) bool {
    return std.mem.eql(u8, sample.payload.object.get("action").?.string, "completed");
}

fn needsJobs(run: Observation, previous: ?[]const Observation) bool {
    if (!completed(run)) return true;
    for (previous orelse return false) |old| {
        if (std.mem.eql(u8, old.identity, run.identity)) return !completed(old);
    }
    return true;
}

fn jobSamples(arena: Allocator, client: anytype, target: Target, runs: []const Observation, previous: ?[]const Observation, progress: *Progress) ![]const Observation {
    var samples: std.ArrayList(Observation) = .empty;
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var budget: usize = watch.observation_page_limit;
    for (runs) |sample| {
        if (target.subject != .workflow_run and !needsJobs(sample, previous)) continue;
        const run = try wire.field(sample.payload, "workflow_run");
        const run_id = try wire.id(run, "id");
        const attempt = try wire.id(run, "run_attempt");
        var page: u8 = 1;
        var total: ?u64 = null;
        while (true) : (page += 1) {
            if (budget == 0) return error.ObservationLimit;
            budget -= 1;
            const root = try read(arena, client, target, "actions/runs/{d}/attempts/{d}/jobs?per_page={d}&page={d}", .{ run_id, attempt, page_size, page });
            const count = try wire.number(root, "total_count");
            if (total != null and total.? != count) return error.ObservationGap;
            total = count;
            const remaining = count - @as(u64, page - 1) * page_size;
            for (try rows(root, "jobs", remaining)) |job| {
                if (try wire.id(job, "run_id") != run_id) return invalid;
                if (job.object.contains("run_attempt") and try wire.id(job, "run_attempt") != attempt) return invalid;
                if ((try seen.getOrPut(arena, try wire.id(job, "id"))).found_existing) return invalid;
                try samples.append(arena, try wire.observation(arena, .workflow_job, job, false));
            }
            if (remaining <= page_size) break;
        }
    }
    progress.runs = runs;
    return samples.items;
}

const Source = enum { check_run, status, workflow_run, workflow_job };

const Scope = struct {
    sha: Text,
    pull: ?Value = null,

    fn resolve(a: Allocator, client: anytype, target: Target) !Scope {
        switch (target.subject) {
            .commit => |sha| return .{ .sha = sha },
            .pull_request => |number| {
                const pull = try read(a, client, target, "pulls/{d}", .{number});
                if (try wire.id(pull, "number") != number) return invalid;
                return .{ .sha = (try wire.text(try wire.field(pull, "head"), "sha", false)).string, .pull = pull };
            },
            else => return error.UnsupportedTarget,
        }
    }

    fn requireHead(self: Scope, value: Value, key: Text) !void {
        if (!std.ascii.eqlIgnoreCase(self.sha, (try wire.text(value, key, false)).string)) return error.ObservationGap;
    }
};

fn previousOnHead(head: workflows.Digest, saved: ?poll.Checkpoint, previous: ?[]const Observation) !?[]const Observation {
    const prior = previous orelse return null;
    if (prior.len == 0) return prior;
    const checkpoint_head = if (saved) |checkpoint| checkpoint.head else null;
    const prior_head = checkpoint_head orelse try workflows.sha((try wire.text(try wire.field(prior[0].payload, "workflow_run"), "head_sha", false)).string);
    return if (std.meta.eql(head, prior_head)) prior else &.{};
}

fn pullRuns(a: Allocator, client: anytype, target: Target, scope: Scope, head: workflows.Digest, prior: []const Observation, progress: *Progress) ![]const Observation {
    const pull = try poll.pullFromJson(a, scope.pull.?) orelse return invalid;
    const pr = watch.PrKey{ .owner = target.owner, .repo = target.repo, .number = pull.number };
    const state = try a.create(poll.State);
    state.init();
    if (progress.workflow_state) |saved| try state.restore(saved);
    const tracker = try watch.AttemptTracker.restore(a, head, try attempts(a, prior));
    var reader = run_reader.RunReader(@TypeOf(client)){ .arena = a, .client = client, .pr = pr };
    const result = try poll.sample(a, &reader, pr, head, pull, state, &tracker);
    if (result.coverage != .complete) return error.ObservationGap;
    const count = result.exact.len + result.outstanding.len + result.current.len + result.retained.len;
    var output: std.ArrayList(Observation) = .initBuffer(try a.alloc(Observation, count));
    for (result.exact) |attempt| output.appendAssumeCapacity(try reader.recovered(attempt.key));
    for (result.outstanding) |key| {
        output.appendAssumeCapacity(retainedAttempt(prior[tracker.position(key)], reader.attempted(key)));
    }
    for (result.current) |attempt| output.appendAssumeCapacity(try reader.observed(attempt.key.run));
    retainPrevious(&output, &tracker, prior, result.retained);
    if (result.attribution_incomplete) {
        if (output.items.len == 0) return error.ObservationGap;
        output.items[0].workflow_pending = true;
    }
    progress.workflow_state = state.checkpoint();
    return output.items;
}

fn commitStatus(a: Allocator, row: Value, sha: Text) !Observation {
    const context = try wire.text(row, "context", false);
    var comparison: std.json.ObjectMap = .{};
    try comparison.put(a, "state", try wire.text(row, "state", false));
    for ([_]Text{ "description", "target_url" }) |key| {
        try comparison.put(a, key, if (row.object.contains(key)) try wire.text(row, key, true) else .null);
    }
    var payload = try comparison.clone(a);
    try payload.put(a, "event", .{ .string = "status" });
    try payload.put(a, "id", try wire.field(row, "id"));
    try payload.put(a, "sha", .{ .string = sha });
    try payload.put(a, "context", context);
    return .{
        .identity = try std.fmt.allocPrint(a, "status/{s}/{s}", .{ sha, context.string }),
        .comparison = .{ .object = comparison },
        .payload = .{ .object = payload },
    };
}

pub fn observeScoped(arena: Allocator, client: anytype, target: Target, event: Text, previous: ?[]const Observation, progress: *Progress) ![]const Observation {
    const source = std.meta.stringToEnum(Source, event) orelse return error.UnsupportedEvent;
    const scope = try Scope.resolve(arena, client, target);
    const head = try workflows.sha(scope.sha);
    const is_run = source == .workflow_run or source == .workflow_job;
    if (is_run and scope.pull != null) {
        const prior = try previousOnHead(head, progress.workflow_state, previous);
        const runs = try pullRuns(arena, client, target, scope, head, prior orelse &.{}, progress);
        if (source == .workflow_job) return jobSamples(arena, client, target, runs, prior, progress);
        return runs;
    }
    var results: std.ArrayList(Observation) = .empty;
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var total: ?u64 = null;
    for (1..watch.observation_page_limit + 1) |page| {
        const args = .{ scope.sha, page_size, page };
        const root = switch (source) {
            .check_run => try read(arena, client, target, "commits/{s}/check-runs?per_page={d}&page={d}&filter=all", args),
            .status => try read(arena, client, target, "commits/{s}/status?per_page={d}&page={d}", args),
            .workflow_run, .workflow_job => try read(arena, client, target, "actions/runs?head_sha={s}&per_page={d}&page={d}", args),
        };
        const count = try wire.number(root, "total_count");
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
        for (try rows(root, key, remaining)) |row| {
            if ((try seen.getOrPut(arena, try wire.id(row, "id"))).found_existing) return error.ObservationGap;
            if (source != .status) try scope.requireHead(row, "head_sha");
            try results.append(arena, switch (source) {
                .status => try commitStatus(arena, row, scope.sha),
                .check_run => try wire.observation(arena, .check_run, row, false),
                .workflow_run, .workflow_job => try wire.observation(arena, .workflow_run, row, false),
            });
        }
        if (remaining <= page_size) break;
    }
    if (is_run) return finishRuns(arena, client, target, head, results.items, previous, source == .workflow_job, progress);
    return results.items;
}

const Fixture = struct {
    body: Text,
    job_body: ?Text = null,
    exact: ?Text = null,

    pub fn get(self: Fixture, arena: Allocator, endpoint: transport.Endpoint) !transport.Response {
        const body = if (std.mem.endsWith(u8, endpoint.resource, "/jobs?per_page=100&page=1"))
            self.job_body orelse return error.UnexpectedRead
        else if (std.mem.endsWith(u8, endpoint.resource, "/attempts/2"))
            self.exact orelse return error.RequestFailed
        else
            self.body;
        return .{ .status = 200, .body = try arena.dupe(u8, body) };
    }
};

const run_json =
    \\{"id":7,"run_attempt":2,"name":"CI","head_branch":null,"head_sha":"abc","status":"in_progress","conclusion":null,"html_url":"run-url"}
;
const job_json =
    \\{"id":9,"run_id":7,"run_attempt":2,"name":"test","status":"completed","conclusion":"failure","html_url":"job-url","steps":[{"name":"private"}]}
;

test "GitHub CI pins run attempts and parent job IDs, keeping job detail outside payloads" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var progress: Progress = .{};
    const parse = @import("github_target.zig").parse;
    const base = "https://github.com/a/b/actions/runs/";
    const run = try parse(base ++ "7");
    const client: Fixture = .{ .body = run_json, .job_body = "{\"total_count\":1,\"jobs\":[" ++ job_json ++ "]}" };
    const runs = try observe(a, client, run, false, null, &progress);
    try std.testing.expectEqualStrings("workflow_run/7/2", runs[0].identity);
    try std.testing.expect(!runs[0].terminal);
    const jobs = try observe(a, client, run, true, null, &progress);
    try std.testing.expect(!jobs[0].terminal);
    const job = try wire.field(jobs[0].payload, "workflow_job");
    try std.testing.expectEqualStrings("job-url", (try wire.field(job, "html_url")).string);
    try std.testing.expect(!job.object.contains("steps"));
    const direct = Fixture{ .body = job_json };
    const sample = try observe(a, direct, try parse(base ++ "7/job/9"), false, null, &progress);
    try std.testing.expect(sample[0].terminal);
    try std.testing.expectError(invalid, observe(a, direct, try parse(base ++ "8/job/9"), false, null, &progress));
    try std.testing.expectError(invalid, observe(a, direct, try parse(base ++ "7/job/8"), false, null, &progress));
    try std.testing.expectError(invalid, observe(a, client, try parse(base ++ "8"), false, null, &progress));
}

test "GitHub CI direct run owns termination independently of the job source" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var progress: Progress = .{};
    const target = try @import("github_target.zig").parse("https://github.com/a/b/actions/runs/7");
    const incomplete = try std.mem.replaceOwned(u8, a, run_json, "in_progress", "completed");
    try std.testing.expectError(error.ObservationGap, observe(a, Fixture{ .body = incomplete }, target, false, null, &progress));
    const finished = try std.mem.replaceOwned(u8, a, run_json, "\"in_progress\",\"conclusion\":null", "\"completed\",\"conclusion\":\"failure\"");
    for ([_]Text{ run_json, finished }, [_]bool{ false, true }) |body, terminal| {
        for ([_]Text{ "{\"total_count\":0,\"jobs\":[]}", "{\"total_count\":1,\"jobs\":[" ++ job_json ++ "]}" }, 0..) |page, count| {
            const client: Fixture = .{ .body = body, .job_body = page };
            const runs = try observe(a, client, target, false, null, &progress);
            const jobs = try observe(a, client, target, true, null, &progress);
            try std.testing.expectEqual(terminal, runs[0].terminal);
            try std.testing.expectEqual(terminal, progress.runs.?[0].terminal);
            try std.testing.expectEqual(count, jobs.len);
            for (jobs) |job| try std.testing.expect(!job.terminal);
        }
    }
}

test "GitHub CI reports lost active workflows and polls jobs on newly completed attempts" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var progress: Progress = .{};
    const workflow = try @import("github_target.zig").parse("https://github.com/a/b/actions/workflows/ci.yml");
    const prefix = "{\"total_count\":1,\"workflow_runs\":[";
    const first = try observe(a, Fixture{ .body = prefix ++ run_json ++ "]}" }, workflow, false, null, &progress);
    try std.testing.expectError(error.ObservationGap, observe(a, Fixture{ .body = "{\"total_count\":0,\"workflow_runs\":[]}" }, workflow, false, first, &progress));
    const done =
        \\{"id":7,"run_attempt":2,"name":"CI","head_branch":null,"head_sha":"abc","status":"completed","conclusion":"failure","html_url":"run-url"}
    ;
    const client = Fixture{ .body = prefix ++ done ++ "]}", .job_body = "{\"total_count\":1,\"jobs\":[" ++ job_json ++ "]}" };
    const last = try observe(a, client, workflow, false, first, &progress);
    try std.testing.expect(!last[0].terminal);
    try std.testing.expectEqual(0, (try observe(a, client, workflow, true, null, &progress)).len);
    try std.testing.expectEqual(1, (try observe(a, client, workflow, true, first, &progress)).len);
    try std.testing.expectEqualStrings(last[0].identity, progress.runs.?[0].identity);
    try std.testing.expectEqual(0, (try observe(a, client, workflow, true, progress.runs, &progress)).len);
}

test "GitHub CI direct check loopback reads a completed run without log output" {
    const Peer = @import("http").testing.Peer;
    const Client = struct {
        origin: Text,
        deadline: transport.Deadline,
        cancel: transport.Cancel,
        done: *std.atomic.Value(bool),
        peer: *Peer,

        fn respond(peer: *Peer, stream: *Peer.Stream) void {
            peer.respond(stream, 200,
                \\{"id":18,"name":"test","head_sha":"abc","status":"completed","conclusion":"success","html_url":"check-url","output":{"text":"logs"}}
            );
        }

        fn get(self: @This(), a: Allocator, endpoint: transport.Endpoint) !transport.Response {
            const secret: transport.Secret = .{ .bytes = @constCast("synthetic") };
            return transport.getForTest(a, std.testing.io, &secret, endpoint, null, self.deadline, self.cancel, self.origin);
        }

        fn poll(self: @This(), a: Allocator) anyerror![]const Observation {
            defer self.done.store(true, .release);
            var progress: Progress = .{};
            return observe(a, self, try @import("github_target.zig").parse("https://github.com/a/b/runs/18"), false, null, &progress);
        }

        fn step(self: @This()) !bool {
            try self.peer.pump();
            return self.done.load(.acquire);
        }
    };
    const io = std.testing.io;
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const peer = try Peer.start(std.testing.allocator, .{ .on_request = Client.respond });
    defer peer.stop();
    var stopped: std.atomic.Value(bool) = .init(false);
    var done: std.atomic.Value(bool) = .init(false);
    const client = Client{
        .origin = peer.url()[0 .. peer.url().len - "/v1/responses".len],
        .deadline = .fromNow(io, .{ .raw = .fromSeconds(5), .clock = .awake }),
        .cancel = &stopped,
        .done = &done,
        .peer = peer,
    };
    var pending = try std.Io.concurrent(io, Client.poll, .{ client, storage.allocator() });
    @import("test_poll").waitUntil(io, client.deadline, client, Client.step) catch |err| {
        stopped.store(true, .release);
        _ = pending.cancel(io) catch {};
        return err;
    };
    const samples = try pending.await(io);
    try std.testing.expectEqualStrings("/repos/a/b/check-runs/18", peer.streams.items[0].path.items);
    try std.testing.expect(samples[0].terminal);
    try std.testing.expect(!(try wire.field(samples[0].payload, "check_run")).object.contains("output"));
}

test "GitHub CI workflow window rejects lost overlap and excessive job fanout" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var progress: Progress = .{};
    const workflow = try @import("github_target.zig").parse("https://github.com/a/b/actions/workflows/ci.yml");
    var body: std.Io.Writer.Allocating = .init(a);
    try body.writer.writeAll("{\"total_count\":101,\"workflow_runs\":[");
    for (0..page_size) |i| {
        if (i != 0) try body.writer.writeByte(',');
        try body.writer.print("{{\"id\":{d}{s}", .{ i + 1, run_json["{\"id\":7".len..] });
    }
    try body.writer.writeAll("]}");
    const client = Fixture{ .body = body.written(), .job_body = "{\"total_count\":0,\"jobs\":[]}" };
    const first = try observe(a, client, workflow, false, null, &progress);
    try std.testing.expectEqual(page_size, (try observe(a, client, workflow, false, first, &progress)).len);
    try std.testing.expectError(error.ObservationGap, observe(a, client, workflow, false, &.{}, &progress));
    try std.testing.expectError(error.ObservationLimit, observe(a, client, workflow, true, first, &progress));
}

test "GitHub CI rejects unrelated job attempts and incomplete job pages" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var progress: Progress = .{};
    const run = try @import("github_target.zig").parse("https://github.com/a/b/actions/runs/7");
    for ([_]Text{
        \\{"total_count":1,"jobs":[{"id":9,"run_id":7,"run_attempt":3,"name":"test","status":"completed","conclusion":"failure","html_url":"job-url"}]}
        ,
        \\{"total_count":1,"jobs":[{"id":9,"run_id":8,"run_attempt":2,"name":"test","status":"completed","conclusion":"failure","html_url":"job-url"}]}
        ,
        \\{"total_count":1,"jobs":[]}
    }) |jobs| {
        const client = Fixture{ .body = run_json, .job_body = jobs };
        try std.testing.expectError(invalid, observe(a, client, run, true, null, &progress));
        try std.testing.expect(progress.runs == null);
    }
}

test "GitHub CI superseded attempts retain exact run and job completions across retries" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var progress: Progress = .{};
    const target = try @import("github_target.zig").parse("https://github.com/a/b/actions/workflows/ci.yml");
    const active = "{\"total_count\":1,\"workflow_runs\":[" ++ run_json ++ "]}";
    const next = try std.mem.replaceOwned(u8, a, active, "\"run_attempt\":2", "\"run_attempt\":3");
    const exact = try std.mem.replaceOwned(u8, a, run_json, "\"in_progress\",\"conclusion\":null", "\"completed\",\"conclusion\":\"failure\"");
    const initial = try observe(a, Fixture{ .body = active }, target, false, null, &progress);
    const prior = try std.json.parseFromSliceLeaky([]Observation, a, try std.json.Stringify.valueAlloc(a, initial, .{}), .{});
    try std.testing.expectEqual(1, (try observe(a, Fixture{ .body = active }, target, false, prior, &progress)).len);
    const current = try observe(a, Fixture{ .body = next, .exact = exact }, target, false, prior, &progress);
    try std.testing.expectEqual(2, current.len);
    try std.testing.expectEqualStrings("workflow_run/7/2", current[0].identity);
    try std.testing.expect(completed(current[0]));
    try std.testing.expectEqualStrings("workflow_run/7/3", current[1].identity);
    const retry = try observe(a, Fixture{ .body = next, .exact = run_json }, target, false, prior, &progress);
    try std.testing.expectEqual(2, retry.len);
    try std.testing.expect(!completed(retry[0]));
    try std.testing.expect(retry[0].workflow_pending);
    const checkpoint = try std.json.Stringify.valueAlloc(a, retry, .{});
    const restored = try std.json.parseFromSliceLeaky([]Observation, a, checkpoint, .{});
    try std.testing.expectEqual(retry[0].workflow_rotation, restored[0].workflow_rotation);
    progress.runs = prior;
    const failed = Fixture{ .body = next };
    const partial = try observe(a, failed, target, false, prior, &progress);
    try std.testing.expectEqual(2, partial.len);
    try std.testing.expect(partial[0].workflow_pending and !partial[1].workflow_pending);
    try std.testing.expectEqualStrings("workflow_run/7/3", partial[1].identity);
    try std.testing.expectEqualStrings(prior[0].identity, partial[0].identity);
    try std.testing.expectError(error.UnexpectedRead, observe(a, failed, target, true, progress.runs, &progress));
    try std.testing.expectEqualStrings(prior[0].identity, progress.runs.?[0].identity);
    const Jobs = struct {
        list: Text,
        old: Text,

        pub fn get(self: @This(), arena: Allocator, endpoint: transport.Endpoint) !transport.Response {
            const body = if (std.mem.endsWith(u8, endpoint.resource, "/attempts/2/jobs?per_page=100&page=1"))
                "{\"total_count\":1,\"jobs\":[" ++ job_json ++ "]}"
            else if (std.mem.endsWith(u8, endpoint.resource, "/attempts/3/jobs?per_page=100&page=1"))
                "{\"total_count\":0,\"jobs\":[]}"
            else if (std.mem.endsWith(u8, endpoint.resource, "/attempts/2"))
                self.old
            else
                self.list;
            return .{ .status = 200, .body = try arena.dupe(u8, body) };
        }
    };
    const jobs = try observe(a, Jobs{ .list = next, .old = exact }, target, true, restored, &progress);
    try std.testing.expectEqual(1, jobs.len);
    try std.testing.expectEqualStrings("workflow_job/9", jobs[0].identity);
    try std.testing.expect(completed(progress.runs.?[0]));
    try std.testing.expect(!progress.runs.?[0].workflow_pending);
    try std.testing.expectEqual(1, (try observe(a, Fixture{ .body = next }, target, false, progress.runs, &progress)).len);
}

const test_sha = "0123456789abcdef0123456789abcdef01234567";
const ScopedFixture = struct {
    body: Text,
    exact: ?Text = null,
    jobs: ?Text = null,
    corroborate: bool = false,
    requests: ?*usize = null,
    job_requests: ?*usize = null,
    fault: ?Fault = null,
    graphql_client: ?*@import("github_client.zig").Client = null,

    const Fault = enum { denied, malformed, transient };

    fn unavailable(self: ScopedFixture, a: Allocator) !transport.Response {
        return switch (self.fault.?) {
            .denied => .{ .status = 403, .body = try a.dupe(u8, "{}") },
            .malformed => .{ .status = 200, .body = try a.dupe(u8, "{") },
            .transient => error.RequestFailed,
        };
    }

    pub const getFresh = get;

    pub fn get(self: ScopedFixture, a: Allocator, endpoint: transport.Endpoint) !transport.Response {
        const pull =
            \\{"number":3,"base":{"repo":{"id":10}},"head":{"sha":"0123456789abcdef0123456789abcdef01234567","ref":"topic","repo":{"id":20,"owner":{"login":"fork"}}}}
        ;
        const path = endpoint.resource;
        if (self.job_requests) |count| {
            if (std.mem.indexOf(u8, path, "/jobs?") != null) count.* += 1;
        }
        if (self.fault != null and self.corroborate and std.mem.startsWith(u8, path, "/repos/a/b/pulls?")) return self.unavailable(a);
        const bytes = if (std.mem.eql(u8, path, "/repos/a/b/pulls/3"))
            pull
        else if (std.mem.startsWith(u8, path, "/repos/a/b/pulls?"))
            "[{\"created_at\":\"2026-11-10T12:00:00Z\"," ++ pull[1..] ++ "]"
        else if (self.jobs != null and std.mem.endsWith(u8, path, "/jobs?per_page=100&page=1"))
            self.jobs.?
        else if (std.mem.endsWith(u8, path, "/attempts/1/jobs?per_page=100&page=1"))
            if (std.mem.indexOf(u8, path, "/runs/1/") != null)
                \\{"total_count":1,"jobs":[{"id":9,"run_id":1,"name":"test","status":"completed","conclusion":"success","html_url":"job-url"}]}
            else
                \\{"total_count":1,"jobs":[{"id":8,"run_id":2,"name":"test","status":"completed","conclusion":"success","html_url":"job-url"}]}
        else if (std.mem.endsWith(u8, path, "/attempts/1") or std.mem.endsWith(u8, path, "/attempts/2")) blk: {
            if (self.requests) |count| count.* += 1;
            break :blk self.exact orelse return error.UnexpectedExact;
        } else if (std.mem.indexOf(u8, path, "/attempts/") != null)
            return error.UnexpectedExact
        else
            self.body;
        return .{ .status = 200, .body = try a.dupe(u8, bytes) };
    }

    const proof =
        \\{"data":{"repository":{"pullRequest":{"number":3,"headRefOid":"0123456789abcdef0123456789abcdef01234567","statusCheckRollup":{"commit":{"oid":"0123456789abcdef0123456789abcdef01234567"},"contexts":{"totalCount":1,"pageInfo":{"hasNextPage":false},"nodes":[{"__typename":"CheckRun","checkSuite":{"databaseId":12,"workflowRun":{"databaseId":2}}}]}}}}}}
    ;

    pub fn graphql(self: ScopedFixture, a: Allocator, request: transport.GraphqlRequest) !transport.Response {
        if (self.graphql_client) |client| return client.graphql(a, request);
        if (!self.corroborate and self.fault != null) return self.unavailable(a);
        if (!self.corroborate) return error.UnexpectedGraphql;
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
    var progress: Progress = .{};
    const parse = @import("github_target.zig").parse;
    var client = ScopedFixture{ .body = comptime "{\"total_count\":2,\"workflow_runs\":[" ++ linkedRun("1", "4") ++ "," ++ linkedRun("2", "3") ++ "]}" };
    const pr = try parse("https://github.com/a/b/pull/3");
    const runs = try observeScoped(a, &client, pr, "workflow_run", null, &progress);
    try std.testing.expectEqual(1, runs.len);
    try std.testing.expectEqualStrings("workflow_run/2/1", runs[0].identity);
    try std.testing.expect(!runs[0].terminal);
    try std.testing.expectEqual(0, (try observeScoped(a, &client, pr, "workflow_job", null, &progress)).len);
    try std.testing.expectEqual(1, progress.runs.?.len);
    try std.testing.expectEqualStrings(runs[0].identity, progress.runs.?[0].identity);
    const commit = try parse("https://github.com/a/b/commit/" ++ test_sha);
    try std.testing.expectEqual(2, (try observeScoped(a, &client, commit, "workflow_run", null, &progress)).len);
}

test "GitHub CI commit status delivers changes per head and context independent of posting id" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const args = try std.json.parseFromSliceLeaky(Value, a,
        \\{"only":["status"]}
    , .{});
    const subscription = (try @import("github_selector.zig").parse(a, args, .commit)).ok;
    const Posting = struct {
        id: u64 = 8,
        context: Text = "ci/lint",
        state: Text = "failure",
        description: ?Text = "two errors",
        target_url: ?Text = "https://ci.example/1",

        fn observe(self: @This(), arena: Allocator, sha: Text) !Observation {
            const bytes = try std.json.Stringify.valueAlloc(arena, self, .{});
            return commitStatus(arena, try std.json.parseFromSliceLeaky(Value, arena, bytes, .{}), sha);
        }
    };
    const first = try (Posting{ .id = 7 }).observe(a, test_sha);
    const checkpoint = try std.json.Stringify.valueAlloc(a, first, .{});
    const previous = try std.json.parseFromSliceLeaky(Observation, a, checkpoint, .{});
    const Case = struct { posting: Posting, sha: Text = test_sha, deliveries: usize = 1 };
    for ([_]Case{
        .{ .posting = .{}, .deliveries = 0 },
        .{ .posting = .{ .context = "CI/Lint" } },
        .{ .posting = .{ .state = "success" } },
        .{ .posting = .{ .description = "one error" } },
        .{ .posting = .{ .description = null } },
        .{ .posting = .{ .target_url = "https://ci.example/2" } },
        .{ .posting = .{ .target_url = null } },
        .{ .posting = .{ .context = "ci/test" } },
        .{ .posting = .{}, .sha = "1123456789abcdef0123456789abcdef01234567" },
    }) |case| {
        const current = try case.posting.observe(a, case.sha);
        const changes = try @import("github_sample.zig").compare(a, subscription, &.{previous}, &.{current});
        try std.testing.expectEqual(case.deliveries, changes.deliveries.items.len);
        if (case.deliveries != 0) try std.testing.expectEqual(case.posting.id, try wire.id(changes.deliveries.items[0].payload, "id"));
    }
}

test "GitHub CI pins checks and statuses to the requested head" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var progress: Progress = .{};
    const target = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
    var client = ScopedFixture{ .body =
        \\{"sha":"0123456789abcdef0123456789abcdef01234567","total_count":1,"statuses":[{"id":7,"context":"lint","state":"failure","target_url":null}]}
    };
    const samples = try observeScoped(a, &client, target, "status", null, &progress);
    try std.testing.expectEqualStrings("failure", (try wire.field(samples[0].payload, "state")).string);
    try std.testing.expectEqualStrings(test_sha, (try wire.field(samples[0].payload, "sha")).string);
    var wrong = ScopedFixture{ .body =
        \\{"total_count":1,"check_runs":[{"id":7,"head_sha":"other"}]}
    };
    try std.testing.expectError(error.ObservationGap, observeScoped(a, &wrong, target, "check_run", null, &progress));
}

test "GitHub CI recovers a superseded PR attempt before the rerun and only once" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var progress: Progress = .{};
    const pr = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
    const first = comptime linkedRun("2", "3");
    const page = "{\"total_count\":1,\"workflow_runs\":[" ++ first ++ "]}";
    const active = try std.mem.replaceOwned(u8, a, page, "\"completed\",\"conclusion\":\"success\"", "\"in_progress\",\"conclusion\":null");
    var client: ScopedFixture = .{ .body = active };
    const initial = try observeScoped(a, &client, pr, "workflow_run", null, &progress);
    const original = progress.workflow_state;
    const rerun = try std.mem.replaceOwned(u8, a, page, "\"run_attempt\":1", "\"run_attempt\":2");
    const failure = try std.mem.replaceOwned(u8, a, first, "success", "failure");
    client.body = rerun;
    client.exact = failure;
    const results = try observeScoped(a, &client, pr, "workflow_run", initial, &progress);
    try std.testing.expectEqual(2, results.len);
    try std.testing.expectEqualStrings("workflow_run/2/1", results[0].identity);
    try std.testing.expectEqualStrings("failure", (try wire.text(try wire.field(results[0].payload, "workflow_run"), "conclusion", false)).string);
    try std.testing.expectEqualStrings("workflow_run/2/2", results[1].identity);
    client.exact = null;
    const next = try observeScoped(a, &client, pr, "workflow_run", results, &progress);
    try std.testing.expectEqual(1, next.len);
    try std.testing.expectEqualStrings(results[1].identity, next[0].identity);
    for ([_]bool{ false, true }) |exact| {
        progress.workflow_state = original;
        client.body = if (exact) rerun else comptime "{\"total_count\":1,\"workflow_runs\":[" ++ linkedRun("2", "4") ++ "]}";
        client.exact = if (exact) linkedRun("2", "4") else null;
        const conflicting = try observeScoped(a, &client, pr, "workflow_run", initial, &progress);
        try std.testing.expectEqual(0, conflicting.len);
        const bytes = try std.json.Stringify.valueAlloc(a, progress.workflow_state.?, .{});
        progress.workflow_state = try std.json.parseFromSliceLeaky(poll.Checkpoint, a, bytes, .{});
        client.body = page;
        try std.testing.expectEqual(0, (try observeScoped(a, &client, pr, "workflow_run", conflicting, &progress)).len);
        progress.workflow_state.?.head = @as(watch.Digest, @splat(0));
        try std.testing.expectEqual(1, (try observeScoped(a, &client, pr, "workflow_run", conflicting, &progress)).len);
    }
}

test "GitHub CI run and job checkpoints retain superseded attempts until one exact completion" {
    const sources = @import("github_sources.zig");
    const backing = @import("github_checkpoint.zig");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const done = comptime linkedRun("2", "3");
    const incomplete = try std.mem.replaceOwned(u8, a, done, "\"success\"", "null");
    const page = "{\"total_count\":1,\"workflow_runs\":[" ++ done ++ "]}";
    const active = try std.mem.replaceOwned(u8, a, page, "\"completed\",\"conclusion\":\"success\"", "\"in_progress\",\"conclusion\":null");
    const rerun = try std.mem.replaceOwned(u8, a, active, "\"run_attempt\":1", "\"run_attempt\":2");
    const empty = "{\"total_count\":0,\"workflow_runs\":[]}";
    const no_jobs = "{\"total_count\":0,\"jobs\":[]}";
    const Step = struct { list: Text, exact: ?Text = null, jobs: ?Text = no_jobs, reads: usize, delivery: ?u64 = null, settled: bool = false };
    for ([_]Text{ "https://github.com/a/b/pull/3", "https://github.com/a/b/commit/" ++ test_sha }) |url| {
        const target = try @import("github_target.zig").parse(url);
        for ([_]Text{ "workflow_run", "workflow_job" }) |event| {
            const jobs = std.mem.eql(u8, event, "workflow_job");
            const args = try std.json.parseFromSliceLeaky(Value, a, try std.json.Stringify.valueAlloc(a, .{ .only = .{event} }, .{}), .{});
            const sub = (try @import("github_selector.zig").parse(a, args, target.kind())).ok;
            var source: sources.Source = .{ .name = event };
            var pool: backing.TestPool = undefined;
            var history = backing.Storage.init(try pool.open());
            defer pool.deinit();
            for ([_]Step{
                .{ .list = active, .reads = 0 },
                .{ .list = rerun, .exact = "{}", .reads = 1, .delivery = if (jobs) null else 2 },
                .{ .list = rerun, .exact = incomplete, .reads = 1 },
                .{ .list = empty, .exact = linkedRun("1", "3"), .reads = 1 },
                .{ .list = empty, .exact = "{}", .reads = 1 },
                .{ .list = page, .exact = "{}", .reads = 1 },
                .{ .list = empty, .exact = done, .jobs = null, .reads = 1, .delivery = 1 },
                .{ .list = empty, .reads = 0, .settled = true },
                .{ .list = page, .jobs = null, .reads = 0, .settled = true },
                .{ .list = active, .reads = 0, .settled = true },
                .{ .list = page, .jobs = null, .reads = 0, .settled = true },
            }) |step| {
                var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena.deinit();
                const scratch = arena.allocator();
                const previous = try source.previous(scratch, &history);
                var reads: usize = 0;
                var job_reads: usize = 0;
                var client: ScopedFixture = .{ .body = step.list, .exact = step.exact, .requests = &reads, .jobs = step.jobs, .job_requests = &job_reads };
                const current = try sources.observe(scratch, &client, target, event, previous);
                try std.testing.expectEqual(step.reads, reads);
                if (step.settled) try std.testing.expectEqual(0, job_reads);
                const changes = try @import("github_sample.zig").compare(scratch, sub, if (previous) |old| old.rows else null, current.rows);
                try std.testing.expectEqual(@as(usize, @intFromBool(step.delivery != null)), changes.deliveries.items.len);
                if (step.delivery) |attempt| {
                    const delivered = changes.deliveries.items[0];
                    try std.testing.expect(delivered.end == null);
                    const item = try wire.field(delivered.payload, event);
                    try std.testing.expectEqual(@as(u64, 2), try wire.id(item, if (jobs) "run_id" else "id"));
                    if (!jobs) try std.testing.expectEqual(attempt, try wire.id(item, "run_attempt"));
                    try std.testing.expectEqualStrings(if (attempt == 1) "completed" else "in_progress", (try wire.text(delivered.payload, "action", false)).string);
                }
                try source.save(&history, 0, current);
            }
        }
    }
}

test "GitHub CI delivers one valid completion with or without an incomplete listing" {
    const sources = @import("github_sources.zig");
    const compare = @import("github_sample.zig").compare;
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const done = comptime "{\"total_count\":1,\"workflow_runs\":[" ++ linkedRun("2", "3") ++ "]}";
    const incomplete = try std.mem.replaceOwned(u8, a, done, "\"success\"", "null");
    const active = try std.mem.replaceOwned(u8, a, incomplete, "completed", "in_progress");
    const args = try std.json.parseFromSliceLeaky(Value, a, "{\"only\":[\"workflow_run\"]}", .{});
    const base = "https://github.com/a/b/";
    for ([_]Text{ base ++ "actions/workflows/ci.yml", base ++ "commit/" ++ test_sha, base ++ "pull/3" }) |url| {
        const target = try @import("github_target.zig").parse(url);
        const sub = (try @import("github_selector.zig").parse(a, args, target.kind())).ok;
        var client: ScopedFixture = .{ .body = active };
        const initial = try sources.observe(a, &client, target, "workflow_run", null);
        try std.testing.expectEqual(0, (try compare(a, sub, null, initial.rows)).deliveries.items.len);
        for ([_]bool{ false, true }) |gap| {
            if (gap) {
                client.body = incomplete;
                try std.testing.expectError(error.ObservationGap, sources.observe(a, &client, target, "workflow_run", initial));
            }
            client.body = done;
            const current = try sources.observe(a, &client, target, "workflow_run", initial);
            const changes = try compare(a, sub, initial.rows, current.rows);
            try std.testing.expectEqual(1, changes.deliveries.items.len);
            const delivery = changes.deliveries.items[0];
            try std.testing.expect(delivery.end == null);
            try std.testing.expectEqualStrings("completed", (try wire.text(delivery.payload, "action", false)).string);
            const run = try wire.field(delivery.payload, "workflow_run");
            try std.testing.expectEqualStrings("success", (try wire.text(run, "conclusion", false)).string);
            const repeated = try sources.observe(a, &client, target, "workflow_run", current);
            try std.testing.expectEqual(0, (try compare(a, sub, current.rows, repeated.rows)).deliveries.items.len);
        }
        client.body = incomplete;
        try std.testing.expectError(error.ObservationGap, sources.observe(a, &client, target, "workflow_run", null));
    }
}

test "GitHub CI completed attempts reject stale and regressed listings but allow a rerun" {
    const sources = @import("github_sources.zig");
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const first = comptime "{\"total_count\":1,\"workflow_runs\":[" ++ linkedRun("2", "3") ++ "]}";
    const second = try std.mem.replaceOwned(u8, a, first, "\"run_attempt\":1", "\"run_attempt\":2");
    const active = try std.mem.replaceOwned(u8, a, second, "\"completed\",\"conclusion\":\"success\"", "\"in_progress\",\"conclusion\":null");
    const third = try std.mem.replaceOwned(u8, a, active, "\"run_attempt\":2", "\"run_attempt\":3");
    const changed = try std.mem.replaceOwned(u8, a, second, "success", "failure");
    const base = "https://github.com/a/b/";
    for ([_]Text{ base ++ "actions/workflows/ci.yml", base ++ "commit/" ++ test_sha, base ++ "pull/3" }) |url| {
        const target = try @import("github_target.zig").parse(url);
        const args = try std.json.parseFromSliceLeaky(Value, a, "{\"only\":[\"workflow_run\"]}", .{});
        const sub = (try @import("github_selector.zig").parse(a, args, target.kind())).ok;
        var previous: ?sources.Checkpoint = null;
        var reads: usize = 0;
        for ([_]Text{ second, first, second, second, active, changed, second, third }, [_]usize{ 0, 0, 0, 0, 0, 0, 0, 1 }) |list, count| {
            var client: ScopedFixture = .{ .body = list, .requests = &reads };
            const current = try sources.observe(a, &client, target, "workflow_run", previous);
            const changes = try @import("github_sample.zig").compare(a, sub, if (previous) |old| old.rows else null, current.rows);
            try std.testing.expectEqual(count, changes.deliveries.items.len);
            if (count == 1) {
                try std.testing.expectEqual(3, try wire.id(try wire.field(changes.deliveries.items[0].payload, "workflow_run"), "run_attempt"));
            }
            try std.testing.expectEqual(0, reads);
            previous = current;
        }
    }
}

test "GitHub CI stale listings cannot displace an outstanding exact read or add a second one" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const first = comptime "{\"total_count\":1,\"workflow_runs\":[" ++ linkedRun("2", "3") ++ "]}";
    const active = try std.mem.replaceOwned(u8, a, first, "\"completed\",\"conclusion\":\"success\"", "\"in_progress\",\"conclusion\":null");
    const second = try std.mem.replaceOwned(u8, a, active, "\"run_attempt\":1", "\"run_attempt\":2");
    const third = try std.mem.replaceOwned(u8, a, active, "\"run_attempt\":1", "\"run_attempt\":3");
    const empty = "{\"total_count\":0,\"workflow_runs\":[]}";
    for ([_]Text{ "https://github.com/a/b/pull/3", "https://github.com/a/b/commit/" ++ test_sha }) |url| {
        const target = try @import("github_target.zig").parse(url);
        var progress: Progress = .{};
        var previous: ?[]const Observation = null;
        for ([_]Text{ second, third, empty, active, empty }, [_]usize{ 1, 2, 1, 1, 1 }) |list, count| {
            var reads: usize = 0;
            var client: ScopedFixture = .{ .body = list, .exact = "{}", .requests = &reads };
            const current = try observeScoped(a, &client, target, "workflow_run", previous, &progress);
            try std.testing.expectEqual(@intFromBool(previous != null), reads);
            try std.testing.expectEqual(count, current.len);
            try std.testing.expectEqualStrings("workflow_run/2/2", current[0].identity);
            previous = current;
        }
    }
}

test "GitHub CI a changed PR head starts without prior attempts or completed job evidence" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const target = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
    const page = comptime "{\"total_count\":1,\"workflow_runs\":[" ++ linkedRun("2", "3") ++ "]}";
    var client: ScopedFixture = .{ .body = page };
    var progress: Progress = .{};
    const prior = try observeScoped(a, &client, target, "workflow_run", null, &progress);
    const duplicate = [_]Observation{ prior[0], prior[0] };
    try std.testing.expectError(error.DuplicateIdentity, observeScoped(a, &client, target, "workflow_run", &duplicate, &progress));
    progress.workflow_state.?.head = @as(watch.Digest, @splat(0));
    const jobs = try observeScoped(a, &client, target, "workflow_job", &duplicate, &progress);
    try std.testing.expectEqual(1, jobs.len);
    try std.testing.expectEqualStrings("workflow_job/8", jobs[0].identity);
}

test "GitHub CI restores corroborated PR proof without requiring rollup access again" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var progress: Progress = .{};
    const pr = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
    const run = comptime linkedRun("2", "3");
    const end = comptime std.mem.indexOf(u8, run, "\"pull_requests\"").?;
    const page = "{\"total_count\":1,\"workflow_runs\":[" ++ run[0..end] ++ "\"check_suite_id\":12,\"pull_requests\":[]}]}";
    const active = try std.mem.replaceOwned(u8, a, page, "\"completed\",\"conclusion\":\"success\"", "\"in_progress\",\"conclusion\":null");
    var client: ScopedFixture = .{ .body = active, .corroborate = true };
    const initial = try observeScoped(a, &client, pr, "workflow_run", null, &progress);
    const checkpoint = try std.json.Stringify.valueAlloc(a, initial, .{});
    const prior = try std.json.parseFromSliceLeaky([]Observation, a, checkpoint, .{});
    try std.testing.expectEqual(1, prior.len);
    const bytes = try std.json.Stringify.valueAlloc(a, progress.workflow_state.?, .{});
    client = .{ .body = page };
    progress.workflow_state = try std.json.parseFromSliceLeaky(poll.Checkpoint, a, bytes, .{});
    const done = try observeScoped(a, &client, pr, "workflow_run", prior, &progress);
    try std.testing.expectEqualStrings("completed", (try wire.field(done[0].payload, "action")).string);
}

test "GitHub CI incomplete exact reads preserve pending attempts without hiding current reruns" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    var progress: Progress = .{};
    const pr = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
    const page = comptime "{\"total_count\":4,\"workflow_runs\":[" ++ linkedRun("1", "3") ++ "," ++ linkedRun("2", "3") ++ "," ++ linkedRun("3", "3") ++ "," ++ linkedRun("4", "3") ++ "]}";
    const active = try std.mem.replaceOwned(u8, a, page, "\"completed\",\"conclusion\":\"success\"", "\"in_progress\",\"conclusion\":null");
    var client: ScopedFixture = .{ .body = active };
    const initial = try observeScoped(a, &client, pr, "workflow_run", null, &progress);
    const rerun = try std.mem.replaceOwned(u8, a, page, "\"run_attempt\":1", "\"run_attempt\":2");
    var requests: usize = 0;
    client.body = rerun;
    client.exact = "{}";
    client.requests = &requests;
    const first = try observeScoped(a, &client, pr, "workflow_run", initial, &progress);
    try std.testing.expectEqual(3, requests);
    try std.testing.expectEqual(8, first.len);
    for (first, 0..) |row, i| try std.testing.expectEqual(i < 4 and i != 2, row.workflow_pending);
    const checkpoint = try std.json.Stringify.valueAlloc(a, first, .{});
    const prior = try std.json.parseFromSliceLeaky([]Observation, a, checkpoint, .{});
    client.exact = linkedRun("3", "3");
    const second = try observeScoped(a, &client, pr, "workflow_run", prior, &progress);
    try std.testing.expectEqual(6, requests);
    try std.testing.expectEqualStrings("workflow_run/3/1", second[0].identity);
    try std.testing.expect(!second[0].workflow_pending);
    try std.testing.expectEqualStrings("completed", (try wire.field(second[0].payload, "action")).string);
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
        for ([_]ScopedFixture.Fault{ .denied, .malformed, .transient }) |fault| {
            var client: ScopedFixture = .{ .body = page, .corroborate = rollup_available, .fault = fault };
            var progress: Progress = .{};
            const samples = try observeScoped(a, &client, pr, "workflow_run", null, &progress);
            try std.testing.expectEqual(1, samples.len);
            try std.testing.expectEqualStrings("workflow_run/1/1", samples[0].identity);
            try std.testing.expect(samples[0].workflow_pending);
        }
    }
}

test "GitHub CI delivers confirmed runs and jobs during GraphQL exhaustion and recovers missing proof" {
    const PollPeer = @import("github_subscription.zig").PollPeer;
    const Peer = @import("http").testing.Peer;
    try PollPeer.exercise(struct {
        pub fn respond(peer: *Peer, stream: *Peer.Stream) void {
            peer.respond(stream, 200, ScopedFixture.proof);
        }

        pub fn run(self: *PollPeer) anyerror!void {
            defer self.done.store(true, .release);
            const client = self.client;
            const a = client.memory;
            const pr = try @import("github_target.zig").parse("https://github.com/a/b/pull/3");
            const args = try std.json.parseFromSliceLeaky(Value, a, "{\"only\":[\"workflow_run\",\"workflow_job\"]}", .{});
            const sub = (try @import("github_selector.zig").parse(a, args, .pull_request)).ok;
            const linked = comptime linkedRun("1", "3");
            const other = comptime linkedRun("2", "3");
            const unlinked = comptime other[0..std.mem.indexOf(u8, other, "\"pull_requests\"").?] ++ "\"check_suite_id\":12,\"pull_requests\":[]}";
            for ([_]Text{ linked ++ "," ++ unlinked, unlinked ++ "," ++ linked }) |runs| {
                const page = try std.fmt.allocPrint(a, "{{\"total_count\":2,\"workflow_runs\":[{s}]}}", .{runs});
                for ([_]Text{ "workflow_run", "workflow_job" }, [_]Text{ "id", "run_id" }) |event, id_field| {
                    client.limits.graphql = 2_000_000_120;
                    client.poll_time = client.limits.graphql - 1;
                    const reader: ScopedFixture = .{ .body = page, .graphql_client = client };
                    var progress: Progress = .{};
                    var previous: []const Observation = &.{};
                    for ([_]i64{ 1, 2 }) |run_id| {
                        const current = try observeScoped(a, reader, pr, event, progress.runs orelse previous, &progress);
                        const changes = try @import("github_sample.zig").compare(a, sub, previous, current);
                        try std.testing.expectEqual(1, changes.deliveries.items.len);
                        const row = try wire.field(changes.deliveries.items[0].payload, event);
                        try std.testing.expectEqual(run_id, (try wire.field(row, id_field)).integer);
                        try std.testing.expectEqual(run_id == 1, (progress.runs orelse current)[0].workflow_pending);
                        previous = current;
                        client.poll_time = client.limits.graphql;
                    }
                }
            }
        }
    }, 4, null);
}

test "GitHub CI paged head listings reject a moved total, a repeated row and a short page" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const Client = struct {
        total: u64 = page_size + 1,
        next_total: u64 = page_size + 1,
        next_id: u64 = page_size + 1,
        next_rows: usize = 1,

        pub fn graphql(_: @This(), _: Allocator, _: transport.GraphqlRequest) !transport.Response {
            return error.UnexpectedRead;
        }

        pub fn get(self: @This(), arena: Allocator, endpoint: transport.Endpoint) !transport.Response {
            const first = std.mem.indexOf(u8, endpoint.resource, "&page=1&") != null;
            var body: std.Io.Writer.Allocating = .init(arena);
            try body.writer.print("{{\"total_count\":{d},\"check_runs\":[", .{if (first) self.total else self.next_total});
            for (0..if (first) page_size else self.next_rows) |i| {
                try body.writer.print("{s}{{\"id\":{d},\"name\":\"ci\",\"head_sha\":\"" ++ test_sha ++ "\",\"status\":\"queued\",\"conclusion\":null,\"html_url\":\"u\"}}", .{ if (i == 0) "" else ",", if (first) i + 1 else self.next_id });
            }
            try body.writer.writeAll("]}");
            return .{ .status = 200, .body = body.written() };
        }
    };
    const target = try @import("github_target.zig").parse("https://github.com/a/b/commit/" ++ test_sha);
    var progress: Progress = .{};
    try std.testing.expectEqual(page_size + 1, (try observeScoped(a, Client{}, target, "check_run", null, &progress)).len);
    for ([_]Client{ .{ .next_total = page_size + 2 }, .{ .next_id = 1 } }) |client| {
        try std.testing.expectError(error.ObservationGap, observeScoped(a, client, target, "check_run", null, &progress));
    }
    try std.testing.expectError(invalid, observeScoped(a, Client{ .next_rows = 0 }, target, "check_run", null, &progress));
    const oversized: Client = .{ .total = page_size * watch.observation_page_limit + 1 };
    try std.testing.expectError(error.ObservationLimit, observeScoped(a, oversized, target, "check_run", null, &progress));
}
