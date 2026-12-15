const std = @import("std");
const Target = @import("github_target.zig").Target;
const transport = @import("github_transport.zig");
const decode = @import("github_pages.zig").decode;
const Observation = @import("github_sample.zig").Observation;
const watch = @import("github_pr_watch.zig");
const Attempt = @import("github_workflow_attempt.zig").Attempt;
const poll = @import("github_workflow_poll.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Text = []const u8;
const invalid = error.InvalidResponse;
const page_size = watch.observation_page_size;

pub const Kind = enum { workflow_run, workflow_job, check_run };

pub fn field(value: Value, key: Text) !Value {
    if (value != .object) return invalid;
    return value.object.get(key) orelse invalid;
}

pub fn number(value: Value, key: Text) !u64 {
    const item = try field(value, key);
    if (item != .integer or item.integer < 0) return invalid;
    return @intCast(item.integer);
}

pub fn id(value: Value, key: Text) !u64 {
    const n = try number(value, key);
    if (n == 0) return invalid;
    return n;
}

pub fn text(value: Value, key: Text, nullable: bool) !Value {
    const item = try field(value, key);
    if (item == .string or (nullable and item == .null)) return item;
    return invalid;
}

fn action(kind: Kind, status: Text) Text {
    if (std.mem.eql(u8, status, "completed")) return "completed";
    if (kind == .check_run) return "created";
    if (std.mem.eql(u8, status, "in_progress")) return "in_progress";
    if (kind == .workflow_run) return "requested";
    if (std.mem.eql(u8, status, "waiting")) return "waiting";
    return "queued";
}

pub fn observation(arena: Allocator, kind: Kind, raw: Value, direct: bool) !Observation {
    const event = @tagName(kind);
    const identifier = try id(raw, "id");
    const status = try text(raw, "status", false);
    const verb = action(kind, status.string);
    var item: std.json.ObjectMap = .{};
    try item.put(arena, "id", try field(raw, "id"));
    try item.put(arena, "name", try text(raw, "name", kind == .workflow_run));
    try item.put(arena, "status", status);
    try item.put(arena, "conclusion", try text(raw, "conclusion", true));
    try item.put(arena, "html_url", try text(raw, "html_url", kind == .check_run));
    if (kind != .workflow_job) try item.put(arena, "head_sha", try text(raw, "head_sha", false));
    if (kind == .workflow_job) {
        _ = try id(raw, "run_id");
        try item.put(arena, "run_id", try field(raw, "run_id"));
    }
    const identity = if (kind == .workflow_run) blk: {
        const attempt = try id(raw, "run_attempt");
        try item.put(arena, "head_branch", try text(raw, "head_branch", true));
        try item.put(arena, "run_attempt", try field(raw, "run_attempt"));
        break :blk try std.fmt.allocPrint(arena, "{s}/{d}/{d}", .{ event, identifier, attempt });
    } else try std.fmt.allocPrint(arena, "{s}/{d}", .{ event, identifier });
    var payload: std.json.ObjectMap = .{};
    try payload.put(arena, "event", .{ .string = event });
    try payload.put(arena, "action", .{ .string = verb });
    try payload.put(arena, event, .{ .object = item });
    return .{ .identity = identity, .payload = .{ .object = payload }, .terminal = direct and std.mem.eql(u8, verb, "completed") };
}

pub fn read(arena: Allocator, client: anytype, target: Target, comptime suffix: Text, args: anytype) !Value {
    const path = try std.fmt.allocPrint(arena, "/repos/{s}/{s}/" ++ suffix, .{ target.owner, target.repo } ++ args);
    var response: transport.Response = try client.get(arena, .{ .resource = path });
    defer response.deinit(arena);
    return decode(Value, arena, response);
}

fn single(arena: Allocator, kind: Kind, raw: Value, expected: u64) ![]const Observation {
    if (try id(raw, "id") != expected) return invalid;
    const result = try arena.alloc(Observation, 1);
    result[0] = try observation(arena, kind, raw, true);
    return result;
}

pub fn rows(root: Value, key: Text, expected: u64) ![]const Value {
    const list = try field(root, key);
    if (list != .array or list.array.items.len != @min(page_size, expected)) return invalid;
    return list.array.items;
}

pub fn observe(arena: Allocator, client: anytype, target: Target, jobs: bool, previous_runs: ?[]const Observation) ![]const Observation {
    switch (target.subject) {
        .job => |job| {
            const raw = try read(arena, client, target, "actions/jobs/{d}", .{job.id});
            if (try id(raw, "run_id") != job.run_id) return invalid;
            return single(arena, .workflow_job, raw, job.id);
        },
        .check_run => |check| return single(arena, .check_run, try read(arena, client, target, "check-runs/{d}", .{check}), check),
        .workflow_run => |run| {
            const raw = try read(arena, client, target, "actions/runs/{d}", .{run});
            const samples = try single(arena, .workflow_run, raw, run);
            return finishRuns(arena, client, target, samples, previous_runs, jobs);
        },
        .workflow => |file| {
            const root = try read(arena, client, target, "actions/workflows/{s}/runs?per_page={d}", .{ file, page_size });
            const count = try number(root, "total_count");
            const runs = try rows(root, "workflow_runs", count);
            const samples = try arena.alloc(Observation, runs.len);
            var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
            for (runs, samples) |run, *sample| {
                if ((try seen.getOrPut(arena, try id(run, "id"))).found_existing) return invalid;
                sample.* = try observation(arena, .workflow_run, run, false);
            }
            if (previous_runs) |previous| {
                var overlap = false;
                for (previous) |old| {
                    if (seen.contains(try id(try field(old.payload, "workflow_run"), "id"))) {
                        overlap = true;
                    } else if (!completed(old)) return error.ObservationGap;
                }
                if (count > page_size and !overlap) return error.ObservationGap;
            }
            return finishRuns(arena, client, target, samples, previous_runs, jobs);
        },
        else => return error.UnsupportedTarget,
    }
}

pub fn attemptOf(sample: Observation) !Attempt {
    const row = try field(sample.payload, "workflow_run");
    const sequence = std.math.cast(u32, try id(row, "run_attempt")) orelse return invalid;
    const result = try text(row, "conclusion", true);
    return .{
        .key = .{ .run = @fromBackingInt(try id(row, "id")), .number = @fromBackingInt(sequence) },
        .status = std.meta.stringToEnum(Attempt.Status, (try text(row, "status", false)).string) orelse return invalid,
        .conclusion = if (result == .null) null else std.meta.stringToEnum(Attempt.Conclusion, result.string) orelse return invalid,
    };
}

fn attempts(a: Allocator, samples: []const Observation) ![]Attempt {
    const entries = try a.alloc(Attempt, samples.len);
    for (entries, samples) |*entry, sample| entry.* = try attemptOf(sample);
    return entries;
}

pub fn finishRuns(a: Allocator, client: anytype, target: Target, current: []const Observation, previous: ?[]const Observation, jobs: bool) ![]const Observation {
    const runs = if (previous) |old| try recover(a, client, target, current, old) else current;
    if (!jobs) return runs;
    return jobSamples(a, client, target, runs, previous);
}

pub fn retryExact(err: anyerror) bool {
    return switch (err) {
        error.InvalidResponse, error.AccessDenied, error.HttpFailure, error.RequestFailed => true,
        else => false,
    };
}

fn exactRun(a: Allocator, client: anytype, target: Target, key: Attempt.Key, prior: Observation) !Observation {
    const raw = try read(a, client, target, "actions/runs/{d}/attempts/{d}", .{ @backingInt(key.run), @backingInt(key.number) });
    const exact = try observation(a, .workflow_run, raw, false);
    if (!std.mem.eql(u8, prior.identity, exact.identity)) return invalid;
    const old = try field(prior.payload, "workflow_run");
    if (!std.ascii.eqlIgnoreCase((try text(old, "head_sha", false)).string, (try text(raw, "head_sha", false)).string)) return invalid;
    return if (completed(exact) and (try attemptOf(exact)).conclusion != null) exact else prior;
}

fn recover(a: Allocator, client: anytype, target: Target, current: []const Observation, previous: []const Observation) ![]const Observation {
    const before = try attempts(a, previous);
    const now = try attempts(a, current);
    const due = try watch.AttemptTracker.superseded(before, now, try a.alloc(Attempt.Key, before.len));
    if (due.len == 0) return current;
    var rotation = previous[0].workflow_rotation;
    var storage: [poll.exact_limit]Attempt.Key = undefined;
    const selected = poll.exactReads(due, &rotation, &storage);
    var output: std.ArrayList(Observation) = .empty;
    for (due) |key| {
        const index = for (before, 0..) |entry, i| {
            if (std.meta.eql(entry.key, key)) break i;
        } else unreachable;
        const prior = previous[index];
        var result = prior;
        for (selected) |read_key| {
            if (!std.meta.eql(key, read_key)) continue;
            result = exactRun(a, client, target, key, prior) catch |err| if (retryExact(err)) prior else return err;
            result.workflow_pending = !completed(result);
            break;
        }
        try output.append(a, result);
    }
    try output.appendSlice(a, current);
    output.items[0].workflow_rotation = rotation;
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

pub fn jobSamples(arena: Allocator, client: anytype, target: Target, runs: []const Observation, previous: ?[]const Observation) ![]const Observation {
    var samples: std.ArrayList(Observation) = .empty;
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var budget: usize = watch.observation_page_limit;
    for (runs) |sample| {
        if (target.subject != .workflow_run and !needsJobs(sample, previous)) continue;
        const run = try field(sample.payload, "workflow_run");
        const run_id = try id(run, "id");
        const attempt = try id(run, "run_attempt");
        var page: u8 = 1;
        var total: ?u64 = null;
        while (true) : (page += 1) {
            if (budget == 0) return error.ObservationLimit;
            budget -= 1;
            const root = try read(arena, client, target, "actions/runs/{d}/attempts/{d}/jobs?per_page={d}&page={d}", .{ run_id, attempt, page_size, page });
            const count = try number(root, "total_count");
            if (total != null and total.? != count) return error.ObservationGap;
            total = count;
            const remaining = count - @as(u64, page - 1) * page_size;
            for (try rows(root, "jobs", remaining)) |job| {
                if (try id(job, "run_id") != run_id) return invalid;
                if (job.object.contains("run_attempt") and try id(job, "run_attempt") != attempt) return invalid;
                if ((try seen.getOrPut(arena, try id(job, "id"))).found_existing) return invalid;
                try samples.append(arena, try observation(arena, .workflow_job, job, false));
            }
            if (remaining <= page_size) break;
        }
    }
    client.rememberRuns(runs);
    return samples.items;
}

const Fixture = struct {
    body: Text,
    job_body: ?Text = null,
    exact: ?Text = null,
    saved: ?*?[]const Observation = null,

    pub fn rememberRuns(self: Fixture, runs: []const Observation) void {
        self.saved.?.* = runs;
    }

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
    const parse = @import("github_target.zig").parse;
    const base = "https://github.com/a/b/actions/runs/";
    const run = try parse(base ++ "7");
    var saved: ?[]const Observation = null;
    const client: Fixture = .{ .saved = &saved, .body = run_json, .job_body = "{\"total_count\":1,\"jobs\":[" ++ job_json ++ "]}" };
    const runs = try observe(a, client, run, false, null);
    try std.testing.expectEqualStrings("workflow_run/7/2", runs[0].identity);
    try std.testing.expect(!runs[0].terminal);
    const jobs = try observe(a, client, run, true, null);
    try std.testing.expect(!jobs[0].terminal);
    const job = try field(jobs[0].payload, "workflow_job");
    try std.testing.expectEqualStrings("job-url", (try field(job, "html_url")).string);
    try std.testing.expect(!job.object.contains("steps"));
    const direct = Fixture{ .body = job_json };
    const sample = try observe(a, direct, try parse(base ++ "7/job/9"), false, null);
    try std.testing.expect(sample[0].terminal);
    try std.testing.expectError(invalid, observe(a, direct, try parse(base ++ "8/job/9"), false, null));
    try std.testing.expectError(invalid, observe(a, direct, try parse(base ++ "7/job/8"), false, null));
    try std.testing.expectError(invalid, observe(a, client, try parse(base ++ "8"), false, null));
}

test "GitHub CI direct run owns termination independently of the job source" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const target = try @import("github_target.zig").parse("https://github.com/a/b/actions/runs/7");
    const finished = try std.mem.replaceOwned(u8, a, run_json, "\"in_progress\",\"conclusion\":null", "\"completed\",\"conclusion\":\"failure\"");
    for ([_]Text{ run_json, finished }, [_]bool{ false, true }) |body, terminal| {
        for ([_]Text{ "{\"total_count\":0,\"jobs\":[]}", "{\"total_count\":1,\"jobs\":[" ++ job_json ++ "]}" }, 0..) |page, count| {
            var saved: ?[]const Observation = null;
            const client: Fixture = .{ .saved = &saved, .body = body, .job_body = page };
            const runs = try observe(a, client, target, false, null);
            const jobs = try observe(a, client, target, true, null);
            try std.testing.expectEqual(terminal, runs[0].terminal);
            try std.testing.expectEqual(terminal, saved.?[0].terminal);
            try std.testing.expectEqual(count, jobs.len);
            for (jobs) |job| try std.testing.expect(!job.terminal);
        }
    }
}

test "GitHub CI reports lost active workflows and polls jobs on newly completed attempts" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const workflow = try @import("github_target.zig").parse("https://github.com/a/b/actions/workflows/ci.yml");
    const prefix = "{\"total_count\":1,\"workflow_runs\":[";
    const first = try observe(a, Fixture{ .body = prefix ++ run_json ++ "]}" }, workflow, false, null);
    try std.testing.expectError(error.ObservationGap, observe(a, Fixture{ .body = "{\"total_count\":0,\"workflow_runs\":[]}" }, workflow, false, first));
    const done =
        \\{"id":7,"run_attempt":2,"name":"CI","head_branch":null,"head_sha":"abc","status":"completed","conclusion":"failure","html_url":"run-url"}
    ;
    var saved: ?[]const Observation = null;
    const client = Fixture{ .saved = &saved, .body = prefix ++ done ++ "]}", .job_body = "{\"total_count\":1,\"jobs\":[" ++ job_json ++ "]}" };
    const last = try observe(a, client, workflow, false, first);
    try std.testing.expect(!last[0].terminal);
    try std.testing.expectEqual(0, (try observe(a, client, workflow, true, null)).len);
    try std.testing.expectEqual(1, (try observe(a, client, workflow, true, first)).len);
    try std.testing.expectEqualStrings(last[0].identity, saved.?[0].identity);
    try std.testing.expectEqual(0, (try observe(a, client, workflow, true, saved)).len);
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

        fn rememberRuns(_: @This(), _: []const Observation) void {
            unreachable;
        }

        fn get(self: @This(), a: Allocator, endpoint: transport.Endpoint) !transport.Response {
            const secret: transport.Secret = .{ .bytes = @constCast("synthetic") };
            return transport.getForTest(a, std.testing.io, &secret, endpoint, null, self.deadline, self.cancel, self.origin);
        }

        fn poll(self: @This(), a: Allocator) anyerror![]const Observation {
            defer self.done.store(true, .release);
            return observe(a, self, try @import("github_target.zig").parse("https://github.com/a/b/runs/18"), false, null);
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
    try std.testing.expect(!(try field(samples[0].payload, "check_run")).object.contains("output"));
}

test "GitHub CI workflow window rejects lost overlap and excessive job fanout" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const workflow = try @import("github_target.zig").parse("https://github.com/a/b/actions/workflows/ci.yml");
    var body: std.Io.Writer.Allocating = .init(a);
    try body.writer.writeAll("{\"total_count\":101,\"workflow_runs\":[");
    for (0..page_size) |i| {
        if (i != 0) try body.writer.writeByte(',');
        try body.writer.print("{{\"id\":{d}{s}", .{ i + 1, run_json["{\"id\":7".len..] });
    }
    try body.writer.writeAll("]}");
    const client = Fixture{ .body = body.written(), .job_body = "{\"total_count\":0,\"jobs\":[]}" };
    const first = try observe(a, client, workflow, false, null);
    try std.testing.expectEqual(page_size, (try observe(a, client, workflow, false, first)).len);
    try std.testing.expectError(error.ObservationGap, observe(a, client, workflow, false, &.{}));
    try std.testing.expectError(error.ObservationLimit, observe(a, client, workflow, true, first));
}

test "GitHub CI rejects unrelated job attempts and incomplete job pages" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const run = try @import("github_target.zig").parse("https://github.com/a/b/actions/runs/7");
    for ([_]Text{
        \\{"total_count":1,"jobs":[{"id":9,"run_id":7,"run_attempt":3,"name":"test","status":"completed","conclusion":"failure","html_url":"job-url"}]}
        ,
        \\{"total_count":1,"jobs":[{"id":9,"run_id":8,"run_attempt":2,"name":"test","status":"completed","conclusion":"failure","html_url":"job-url"}]}
        ,
        \\{"total_count":1,"jobs":[]}
    }) |jobs| {
        var saved: ?[]const Observation = null;
        const client = Fixture{ .saved = &saved, .body = run_json, .job_body = jobs };
        try std.testing.expectError(invalid, observe(a, client, run, true, null));
        try std.testing.expect(saved == null);
    }
}

test "GitHub CI superseded attempts retain exact run and job completions across retries" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    const target = try @import("github_target.zig").parse("https://github.com/a/b/actions/workflows/ci.yml");
    const active = "{\"total_count\":1,\"workflow_runs\":[" ++ run_json ++ "]}";
    const next = try std.mem.replaceOwned(u8, a, active, "\"run_attempt\":2", "\"run_attempt\":3");
    const exact = try std.mem.replaceOwned(u8, a, run_json, "\"in_progress\",\"conclusion\":null", "\"completed\",\"conclusion\":\"failure\"");
    const initial = try observe(a, Fixture{ .body = active }, target, false, null);
    const prior = try std.json.parseFromSliceLeaky([]Observation, a, try std.json.Stringify.valueAlloc(a, initial, .{}), .{});
    try std.testing.expectEqual(1, (try observe(a, Fixture{ .body = active }, target, false, prior)).len);
    const current = try observe(a, Fixture{ .body = next, .exact = exact }, target, false, prior);
    try std.testing.expectEqual(2, current.len);
    try std.testing.expectEqualStrings("workflow_run/7/2", current[0].identity);
    try std.testing.expect(completed(current[0]));
    try std.testing.expectEqualStrings("workflow_run/7/3", current[1].identity);
    const retry = try observe(a, Fixture{ .body = next, .exact = run_json }, target, false, prior);
    try std.testing.expectEqual(2, retry.len);
    try std.testing.expect(!completed(retry[0]));
    try std.testing.expect(retry[0].workflow_pending);
    const checkpoint = try std.json.Stringify.valueAlloc(a, retry, .{});
    const restored = try std.json.parseFromSliceLeaky([]Observation, a, checkpoint, .{});
    try std.testing.expectEqual(retry[0].workflow_rotation, restored[0].workflow_rotation);
    var saved: ?[]const Observation = prior;
    const failed = Fixture{ .body = next, .saved = &saved };
    const partial = try observe(a, failed, target, false, prior);
    try std.testing.expectEqual(2, partial.len);
    try std.testing.expect(partial[0].workflow_pending and !partial[1].workflow_pending);
    try std.testing.expectEqualStrings("workflow_run/7/3", partial[1].identity);
    try std.testing.expectEqualStrings(prior[0].identity, partial[0].identity);
    try std.testing.expectError(error.UnexpectedRead, observe(a, failed, target, true, saved));
    try std.testing.expectEqualStrings(prior[0].identity, saved.?[0].identity);
    const Jobs = struct {
        captures: *?[]const Observation,
        list: Text,
        old: Text,

        pub fn rememberRuns(self: @This(), runs: []const Observation) void {
            self.captures.* = runs;
        }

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
    const jobs = try observe(a, Jobs{ .captures = &saved, .list = next, .old = exact }, target, true, restored);
    try std.testing.expectEqual(1, jobs.len);
    try std.testing.expectEqualStrings("workflow_job/9", jobs[0].identity);
    try std.testing.expect(completed(saved.?[0]));
    try std.testing.expect(!saved.?[0].workflow_pending);
    try std.testing.expectEqual(1, (try observe(a, Fixture{ .body = next }, target, false, saved)).len);
}
