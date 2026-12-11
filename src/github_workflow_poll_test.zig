const std = @import("std");
const watch = @import("github_pr_watch.zig");
const workflow = @import("github_workflow_attempt.zig");
const poll = @import("github_workflow_poll.zig");
const baseline = @import("github_watch_baseline.zig");
const Read = poll.Read;
const State = poll.State;
const WirePull = poll.WirePull;
const sample = poll.sample;
const Value = std.json.Value;
const max_rows = watch.observation_page_size * watch.observation_page_limit;
const exact_limit = 3;

const poll_test_sha = "0123456789abcdef0123456789abcdef01234567";
const poll_test_pull =
    \\{"number":2736,"base":{"repo":{"id":10}},"head":{"ref":"feature","repo":{"id":20,"owner":{"login":"fork"}}}}
;
const poll_test_candidate =
    \\{"number":2736,"created_at":"2026-11-10T12:00:00Z","base":{"repo":{"id":10}},"head":{"ref":"feature","repo":{"id":20}}}
;
const poll_test_competitor =
    \\{"number":2737,"created_at":"2026-11-10T12:00:00Z","base":{"repo":{"id":10}},"head":{"sha":"0000000000000000000000000000000000000000","ref":"feature","repo":{"id":20}}}
;
const poll_test_run_identity =
    \\,"check_suite_id":126726978458,"event":"pull_request","created_at":"2026-11-11T12:00:00Z","repository":{"id":10},"head_repository":{"id":20},"head_branch":"feature","head_sha":"
;
const poll_test_run = "{\"id\":46859965472" ++ poll_test_run_identity ++ poll_test_sha ++ "\",\"pull_requests\":[],";
const poll_test_other = "{\"id\":46859965473" ++ poll_test_run_identity ++ poll_test_sha ++ "\",\"pull_requests\":[],\"run_attempt\":1,\"status\":\"queued\",\"conclusion\":null}";
fn pollTestAssociation(comptime number: []const u8) []const u8 {
    return pollTestAssociatedRun("46859965472", number, poll_test_sha);
}

fn pollTestAssociatedRun(comptime id: []const u8, comptime number: []const u8, comptime sha: []const u8) []const u8 {
    return "{\"id\":" ++ id ++ poll_test_run_identity ++ sha ++
        "\",\"pull_requests\":[{\"number\":" ++ number ++ ",\"base\":{\"repo\":{\"id\":10}},\"head\":{\"repo\":{\"id\":20},\"ref\":\"feature\",\"sha\":\"" ++ sha ++ "\"}}],";
}
const poll_test_explicit = pollTestAssociation("2736");
const poll_test_first = poll_test_run ++ "\"run_attempt\":1,\"status\":\"in_progress\",\"conclusion\":null}";
const poll_test_second = poll_test_run ++ "\"run_attempt\":2,\"status\":\"completed\",\"conclusion\":\"success\"}";
const poll_test_exact = poll_test_run ++ "\"run_attempt\":1,\"status\":\"completed\",\"conclusion\":\"failure\"}";
const poll_test_rollup = "{\"data\":{\"repository\":{\"pullRequest\":{\"number\":2736,\"headRefOid\":\"" ++ poll_test_sha ++ "\",\"statusCheckRollup\":{\"commit\":{\"oid\":\"" ++ poll_test_sha ++ "\"},\"contexts\":{\"totalCount\":1,\"pageInfo\":{\"hasNextPage\":false},\"nodes\":[{\"__typename\":\"CheckRun\",\"checkSuite\":{\"databaseId\":126726978458,\"workflowRun\":{\"databaseId\":46859965472}}}]}}}}}}";

const PollFixture = struct {
    scratch: std.mem.Allocator,
    runs: []const u8 = poll_test_first,
    run_count: usize = 1,
    run_link: ?[]const u8 = null,
    rollup_response: ?[]const u8 = poll_test_rollup,
    candidate_rows: ?[]const u8 = "[" ++ poll_test_candidate ++ "]",
    candidate_link: ?[]const u8 = null,
    second_candidate_rows: ?[]const u8 = null,
    exact_response: ?[]const u8 = null,
    calls: [4]usize = @splat(0),
    exact_runs: ?*[exact_limit]workflow.RunId = null,

    const Reply = struct { value: Value, link: ?[]const u8 = null };
    pub fn read(self: *PollFixture, request: Read) !?Reply {
        const bytes = switch (request) {
            .rollup => blk: {
                self.calls[1] += 1;
                break :blk self.rollup_response orelse return null;
            },
            .rest => |rest| switch (rest) {
                .runs => blk: {
                    self.calls[0] += 1;
                    try std.testing.expectEqual(@as(u8, 1), rest.runs.page);
                    break :blk try std.fmt.allocPrint(self.scratch, "{{\"total_count\":{d},\"workflow_runs\":[{s}]}}", .{ self.run_count, self.runs });
                },
                .candidates => blk: {
                    self.calls[2] += 1;
                    try std.testing.expectEqualStrings("fork", rest.candidates.source_owner);
                    break :blk (if (rest.candidates.page == 1) self.candidate_rows else self.second_candidate_rows) orelse return null;
                },
                .exact_attempt => |key| blk: {
                    if (self.exact_runs) |runs| {
                        runs[self.calls[3]] = key.run;
                    } else {
                        try std.testing.expectEqual(@as(u64, 46859965472), @backingInt(key.run));
                    }
                    try std.testing.expectEqual(@as(u32, 1), @backingInt(key.number));
                    self.calls[3] += 1;
                    break :blk self.exact_response orelse return null;
                },
            },
        };
        const link = switch (request) {
            .rollup => null,
            .rest => |rest| switch (rest) {
                .runs => self.run_link,
                .candidates => |page| if (page.page == 1) self.candidate_link else null,
                .exact_attempt => null,
            },
        };
        return .{ .value = try std.json.parseFromSliceLeaky(Value, self.scratch, bytes, .{}), .link = link };
    }
};

test "PRW-ACTIONS run discovery requires links scoped to its REST request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pr: watch.PrKey = .{ .owner = "base", .repo = "repo", .number = 2736 };
    const head = try workflow.sha(poll_test_sha);
    const pull = try std.json.parseFromSliceLeaky(WirePull, a, poll_test_pull, .{ .ignore_unknown_fields = true });
    const tracker: watch.AttemptTracker = .{};
    const filters = "?event=pull_request&head_sha=" ++ poll_test_sha ++ "&per_page=100&page=1";
    const canonical = "<https://api.github.com/repositories/10/actions/runs" ++ filters ++ ">; rel=\"last\"";
    for ([_][]const u8{
        "<https://api.github.com/repositories/20/actions/runs" ++ filters ++ ">; rel=\"last\"",
        "<https://api.github.com/repos/base/other/actions/runs" ++ filters ++ ">; rel=\"last\"",
        "<https://api.github.com/repositories/10/pulls" ++ filters ++ ">; rel=\"last\"",
        "<https://api.github.com/repositories/10/actions/runs" ++ filters ++ "&page=2>; rel=\"last\"",
        "<https://api.github.com/repositories/10/actions/runs?event=pull_request&head_sha=" ++ poll_test_sha ++ "&per_page=30&page=1>; rel=\"last\"",
        "<https://api.github.com/repositories/10/actions/runs?event=push&head_sha=" ++ poll_test_sha ++ "&per_page=100&page=1>; rel=\"last\"",
        "<https://api.github.com/repositories/10/actions/runs?event=pull_request&head_sha=0000000000000000000000000000000000000000&per_page=100&page=1>; rel=\"last\"",
        canonical ++ ", <https://api.github.com/repositories/20/actions/runs" ++ filters ++ ">; rel=\"first\"",
    }) |link| {
        var state: State = .{};
        var fixture: PollFixture = .{ .scratch = a, .run_link = link };
        const result = try sample(a, &fixture, pr, head, pull, &state, &tracker);
        try std.testing.expectEqual(.partial, result.coverage);
        try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, fixture.calls);
    }
    for ([_][]const u8{ canonical, "<https://api.github.com/repos/Base/Repo/actions/runs" ++ filters ++ ">; rel=\"last\"" }) |link| {
        var state: State = .{};
        var fixture: PollFixture = .{ .scratch = a, .run_link = link };
        const result = try sample(a, &fixture, pr, head, pull, &state, &tracker);
        try std.testing.expectEqual(.complete, result.coverage);
        try std.testing.expectEqual(@as(usize, 1), result.current.len);
    }
}

test "PRW-ACTIONS fetch shares proof, refuses ambiguous histories and resolves only owed exact attempts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pr: watch.PrKey = .{ .owner = "base", .repo = "repo", .number = 2736 };
    const head = try workflow.sha(poll_test_sha);
    const pull = try std.json.parseFromSliceLeaky(WirePull, a, poll_test_pull, .{ .ignore_unknown_fields = true });
    var tracker: watch.AttemptTracker = .{};
    var state: State = .{};
    var fixture: PollFixture = .{ .scratch = a };
    const events = try a.create([max_rows]workflow.Attempt);
    for ([_]struct { rows: []const u8, link: ?[]const u8 }{
        .{ .rows = "[" ++ poll_test_candidate ++ "," ++ poll_test_competitor ++ "]", .link = null },
        .{ .rows = "[" ++ poll_test_candidate ++ "]", .link = "<https://api.github.com/repositories/10/pulls?head=fork%3Afeature&state=all&per_page=100&page=2>; rel=\"next\"" },
    }) |scenario| {
        fixture.candidate_rows = scenario.rows;
        fixture.candidate_link = scenario.link;
        const ambiguous = try sample(a, &fixture, pr, head, pull, &state, &tracker);
        try std.testing.expectEqual(@as(usize, 0), ambiguous.current.len);
        try std.testing.expectEqual(scenario.link != null, ambiguous.attribution_incomplete);
    }
    var page = std.Io.Writer.Allocating.init(a);
    defer page.deinit();
    try page.writer.writeAll("[" ++ poll_test_candidate);
    for (1..watch.observation_page_size) |index| {
        try page.writer.print(",{{\"number\":{d},\"created_at\":\"2026-11-12T12:00:00Z\",\"base\":{{\"repo\":{{\"id\":10}}}},\"head\":{{\"ref\":\"feature\",\"repo\":{{\"id\":20}}}}}}", .{index});
    }
    try page.writer.writeByte(']');
    fixture.candidate_rows = page.written();
    fixture.second_candidate_rows = "[]";
    for ([_][]const u8{
        "<https://api.github.com/repositories/20/pulls?head=fork%3Afeature&state=all&per_page=100&page=2>; rel=\"next\"",
        "<https://api.github.com/repositories/10/pulls?head=fork%3AFeature&state=all&per_page=100&page=2>; rel=\"next\"",
        "<https://api.github.com/repositories/10/pulls?head=fork%3Afeature&state=open&per_page=100&page=2>; rel=\"next\"",
    }) |link| {
        fixture.calls = @splat(0);
        fixture.candidate_link = link;
        const result = try sample(a, &fixture, pr, head, pull, &state, &tracker);
        try std.testing.expectEqual(@as(usize, 0), result.current.len);
        try std.testing.expect(result.attribution_incomplete);
        try std.testing.expectEqual(@as(usize, 1), fixture.calls[2]);
    }
    fixture.candidate_link = "<https://api.github.com/repositories/10/pulls?head=fork%3afeature&state=all&per_page=100&page=2>; rel=\"next\"";
    fixture.second_candidate_rows = "[" ++ poll_test_competitor ++ "]";
    const late_competitor = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expectEqual(@as(usize, 0), late_competitor.current.len);
    fixture.second_candidate_rows = "[]";
    const initial = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expectEqual(@as(usize, 1), initial.current.len);
    try std.testing.expectEqual(@as(usize, 0), (try tracker.observe(head, initial.coverage, initial.current, initial.exact, events)).len);
    fixture.calls = @splat(0);
    _ = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, fixture.calls);
    fixture.runs = poll_test_second;
    fixture.exact_response = poll_test_second;
    const advanced = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expectEqual(@as(usize, 0), advanced.exact.len);
    const changes = try tracker.observe(head, advanced.coverage, advanced.current, advanced.exact, events);
    try std.testing.expectEqual(workflow.Attempt.Conclusion.success, changes[0].conclusion.?);
    fixture.exact_response = poll_test_exact;
    const retried = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    const resolved = try tracker.observe(head, retried.coverage, retried.current, retried.exact, events);
    try std.testing.expectEqual(workflow.Attempt.Conclusion.failure, resolved[0].conclusion.?);
    fixture.calls = @splat(0);
    _ = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, fixture.calls);
}

test "PRW-ACTIONS fetch keeps validated rows when empty associations need unavailable proof" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pr: watch.PrKey = .{ .owner = "base", .repo = "repo", .number = 2736 };
    const head = try workflow.sha(poll_test_sha);
    const pull = try std.json.parseFromSliceLeaky(WirePull, a, poll_test_pull, .{ .ignore_unknown_fields = true });
    const events = try a.create([max_rows]workflow.Attempt);
    var tracker: watch.AttemptTracker = .{};
    var state: State = undefined;
    state.init();
    var fixture: PollFixture = .{
        .scratch = a,
        .runs = poll_test_explicit ++ "\"run_attempt\":1,\"status\":\"in_progress\",\"conclusion\":null}",
        .rollup_response = null,
    };
    const first = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expectEqual(@as(usize, 1), first.current.len);
    try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, fixture.calls);
    _ = try tracker.observe(head, first.coverage, first.current, first.exact, events);

    fixture.calls = @splat(0);
    fixture.runs = poll_test_explicit ++ "\"run_attempt\":2,\"status\":\"completed\",\"conclusion\":\"success\"}";
    fixture.exact_response = poll_test_exact;
    const advanced = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expectEqual(.complete, advanced.coverage);
    try std.testing.expect(advanced.attribution_incomplete);
    try std.testing.expectEqual(@as(usize, 1), advanced.current.len);
    try std.testing.expectEqual(@as(usize, 0), advanced.exact.len);
    try std.testing.expectEqual([4]usize{ 1, 1, 0, 1 }, fixture.calls);
    _ = try tracker.observe(head, advanced.coverage, advanced.current, advanced.exact, events);

    fixture.calls = @splat(0);
    fixture.runs = poll_test_second ++ "," ++ poll_test_other;
    fixture.run_count = 2;
    const unavailable = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expectEqual(.complete, unavailable.coverage);
    try std.testing.expect(unavailable.attribution_incomplete);
    try std.testing.expectEqual(@as(usize, 0), unavailable.current.len);
    try std.testing.expectEqual(@as(usize, 0), unavailable.exact.len);
    try std.testing.expectEqual([4]usize{ 1, 1, 0, 1 }, fixture.calls);

    fixture.exact_response = poll_test_explicit ++ "\"run_attempt\":1,\"status\":\"completed\",\"conclusion\":\"failure\"}";
    const explicit_exact = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expect(explicit_exact.attribution_incomplete);
    try std.testing.expectEqual(@as(usize, 0), explicit_exact.current.len);
    try std.testing.expectEqual(@as(usize, 1), explicit_exact.exact.len);

    fixture.calls = @splat(0);
    fixture.rollup_response = poll_test_rollup;
    fixture.candidate_rows = null;
    fixture.exact_response = poll_test_exact;
    const missing_candidates = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expect(missing_candidates.attribution_incomplete);
    try std.testing.expectEqual(@as(usize, 0), missing_candidates.current.len);
    try std.testing.expectEqual(@as(usize, 0), missing_candidates.exact.len);
    try std.testing.expectEqual([4]usize{ 1, 1, 1, 1 }, fixture.calls);

    fixture.calls = @splat(0);
    fixture.candidate_rows = "[" ++ poll_test_candidate ++ "]";
    const recovered = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expect(!recovered.attribution_incomplete);
    try std.testing.expectEqual(@as(usize, 1), recovered.current.len);
    try std.testing.expectEqual(@as(usize, 1), recovered.exact.len);
    try std.testing.expectEqual([4]usize{ 1, 1, 1, 1 }, fixture.calls);

    fixture.calls = @splat(0);
    fixture.rollup_response = null;
    fixture.runs = poll_test_second;
    fixture.run_count = 1;
    const cached = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expect(!cached.attribution_incomplete);
    try std.testing.expectEqual(@as(usize, 1), cached.current.len);
    try std.testing.expectEqual(@as(usize, 1), cached.exact.len);
    try std.testing.expectEqual([4]usize{ 1, 0, 0, 1 }, fixture.calls);
    _ = try tracker.observe(head, cached.coverage, cached.current, cached.exact, events);
    fixture.calls = @splat(0);
    _ = try sample(a, &fixture, pr, head, pull, &state, &tracker);
    try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, fixture.calls);
}

fn checkpointRoundTrip(state: *const State, restored: *State) !void {
    var bytes: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try baseline.saveWorkflow(state, &writer);
    var reader: std.Io.Reader = .fixed(writer.buffered());
    try baseline.loadWorkflow(restored, &reader);
    try std.testing.expectError(error.EndOfStream, reader.takeByte());
}

test "PRW-ACTIONS contradictory matching list or exact replies revoke prior corroboration" {
    const watched: watch.PrKey = .{ .owner = "base", .repo = "repo", .number = 2736 };
    const head = try workflow.sha(poll_test_sha);
    for ([_]bool{ false, true }) |from_exact| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const pull = try std.json.parseFromSliceLeaky(WirePull, a, poll_test_pull, .{ .ignore_unknown_fields = true });
        const tracker = try a.create(watch.AttemptTracker);
        tracker.init();
        const state = try a.create(State);
        state.init();
        var fixture: PollFixture = .{ .scratch = a };
        const first = try sample(a, &fixture, watched, head, pull, state, tracker);
        try std.testing.expectEqual(@as(usize, 1), first.current.len);
        var events: [2]workflow.Attempt = undefined;
        _ = try tracker.observe(head, first.coverage, first.current, first.exact, &events);

        const restored = try a.create(State);
        restored.init();
        try checkpointRoundTrip(state, restored);
        fixture.rollup_response = null;
        fixture.calls = @splat(0);
        const attributed = try sample(a, &fixture, watched, head, pull, restored, tracker);
        try std.testing.expectEqual(@as(usize, 1), attributed.current.len);
        try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, fixture.calls);

        fixture.calls = @splat(0);
        const wrong_link = comptime pollTestAssociation("2737");
        fixture.runs = if (from_exact) poll_test_second else wrong_link ++ "\"run_attempt\":2,\"status\":\"completed\",\"conclusion\":\"success\"}";
        fixture.exact_response = if (from_exact) wrong_link ++ "\"run_attempt\":1,\"status\":\"completed\",\"conclusion\":\"failure\"}" else null;
        const contradicted = try sample(a, &fixture, watched, head, pull, restored, tracker);
        try std.testing.expectEqual(@as(usize, if (from_exact) 1 else 0), fixture.calls[3]);
        try std.testing.expectEqual(@as(usize, 0), contradicted.current.len);
        try std.testing.expectEqual(@as(usize, 0), contradicted.exact.len);

        fixture.calls = @splat(0);
        try checkpointRoundTrip(restored, state);
        fixture.runs = poll_test_second;
        fixture.exact_response = poll_test_exact;
        const withheld = try sample(a, &fixture, watched, head, pull, state, tracker);
        try std.testing.expectEqual(@as(usize, 0), withheld.current.len);
        try std.testing.expectEqual(@as(usize, 0), withheld.exact.len);
        try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, fixture.calls);

        const next_sha = "1123456789abcdef0123456789abcdef01234567";
        const next_head = try workflow.sha(next_sha);
        const next_run = comptime pollTestAssociatedRun("46859965472", "2736", next_sha) ++ "\"run_attempt\":1,\"status\":\"in_progress\",\"conclusion\":null}";
        fixture.runs = next_run;
        const reset = try sample(a, &fixture, watched, next_head, pull, state, tracker);
        try std.testing.expectEqual(@as(usize, 1), reset.current.len);
    }
}

fn rotationTestRuns(comptime attempt: []const u8) []const u8 {
    const suffix = "\"run_attempt\":" ++ attempt ++ ",\"status\":\"in_progress\",\"conclusion\":null}";
    return pollTestAssociatedRun("101", "2736", poll_test_sha) ++ suffix ++ "," ++
        pollTestAssociatedRun("102", "2736", poll_test_sha) ++ suffix ++ "," ++
        pollTestAssociatedRun("103", "2736", poll_test_sha) ++ suffix ++ "," ++
        pollTestAssociatedRun("104", "2736", poll_test_sha) ++ suffix;
}

test "PRW-ACTIONS checkpoint resumes exact-attempt rotation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const watched: watch.PrKey = .{ .owner = "base", .repo = "repo", .number = 2736 };
    const head = try workflow.sha(poll_test_sha);
    const pull = try std.json.parseFromSliceLeaky(WirePull, a, poll_test_pull, .{ .ignore_unknown_fields = true });
    const tracker = try a.create(watch.AttemptTracker);
    tracker.init();
    const state = try a.create(State);
    state.init();
    var exact_runs: [exact_limit]workflow.RunId = undefined;
    var fixture: PollFixture = .{ .scratch = a, .runs = comptime rotationTestRuns("1"), .run_count = 4, .exact_runs = &exact_runs };
    const first = try sample(a, &fixture, watched, head, pull, state, tracker);
    try std.testing.expectEqual(@as(usize, 4), first.current.len);
    var events: [4]workflow.Attempt = undefined;
    _ = try tracker.observe(head, first.coverage, first.current, first.exact, &events);

    const restored = try a.create(State);
    restored.init();
    try checkpointRoundTrip(state, restored);
    fixture.runs = comptime rotationTestRuns("2");
    _ = try sample(a, &fixture, watched, head, pull, restored, tracker);
    try std.testing.expectEqual(@as(usize, exact_limit), fixture.calls[3]);
    try std.testing.expectEqual([exact_limit]workflow.RunId{ @fromBackingInt(104), @fromBackingInt(101), @fromBackingInt(102) }, exact_runs);
}

test "PRW-ACTIONS checkpoint preserves the workflow record bytes" {
    const a = std.testing.allocator;
    const state = try a.create(State);
    defer a.destroy(state);
    state.init();
    const expected = "\x01" ++ (@as([20]u8, @splat(17))) ++
        "\xef\x00\x00\x00\x00\x00\x00\x00\x02\x00\x00\x00" ++
        "f\x00\x00\x00\x00\x00\x00\x00" ++ (@as([32]u8, @splat(8))) ++ "\x01" ++
        "g\x00\x00\x00\x00\x00\x00\x00" ++ (@as([32]u8, @splat(7))) ++ "\x02";
    var reader: std.Io.Reader = .fixed(expected);
    try baseline.loadWorkflow(state, &reader);
    try std.testing.expectError(error.EndOfStream, reader.takeByte());
    var bytes: [expected.len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try baseline.saveWorkflow(state, &writer);
    try std.testing.expectEqualSlices(u8, expected, writer.buffered());
}
