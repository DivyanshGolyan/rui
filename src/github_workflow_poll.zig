const std = @import("std");
const watch = @import("github_pr_watch.zig");
const workflow = @import("github_workflow_attempt.zig");
const requests = @import("github_workflow_requests.zig");

pub const Read = requests.Read;
const Value = std.json.Value;
const max_rows = watch.observation_page_size * watch.observation_page_limit;
const exact_limit = 3;
pub const State = struct {
    head: ?watch.Digest = null,
    confirmed: [max_rows]Identity = undefined,
    len: usize = 0,
    rotation: usize = 0,

    pub fn selectHead(self: *State, head: watch.Digest) void {
        if (self.head == null or !std.mem.eql(u8, &self.head.?, &head)) {
            self.head = head;
            self.len = 0;
            self.rotation = 0;
        }
    }

    fn identity(self: *const State, run: workflow.RunId) ?Identity {
        for (self.confirmed[0..self.len]) |entry| if (entry.run == run) return entry;
        return null;
    }

    fn revoke(self: *State, run: workflow.RunId) void {
        for (self.confirmed[0..self.len]) |*entry| if (entry.run == run) {
            entry.revoked = true;
            return;
        };
    }

    fn remember(self: *State, entry: Identity) void {
        if (self.identity(entry.run) != null or self.len == self.confirmed.len) return;
        self.confirmed[self.len] = entry;
        self.len += 1;
    }
};

const Identity = struct {
    run: workflow.RunId,
    digest: [32]u8,
    revoked: bool = false,

    fn of(run: workflow.Run, watched: workflow.Pull) Identity {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(std.mem.asBytes(&run.base_repo.?));
        hash.update(std.mem.asBytes(&run.source_repo.?));
        hash.update(std.mem.asBytes(&run.created_at));
        const suite = run.suite orelse @as(workflow.SuiteId, @fromBackingInt(0));
        hash.update(std.mem.asBytes(&suite));
        hash.update(&run.head);
        hash.update(std.mem.asBytes(&watched.key.number));
        hash.update(run.source_ref.?);
        return .{ .run = run.attempt.key.run, .digest = hash.finalResult() };
    }
};

const partial: Sample = .{};

pub const Sample = watch.AttemptSample;

const WirePull = struct {
    number: u64,
    base: struct { repo: struct { id: workflow.RepoId } },
    head: struct { ref: []const u8, repo: struct { id: workflow.RepoId, owner: struct { login: []const u8 } } },
};

const CandidatePull = struct {
    number: u64,
    created_at: []const u8,
    base: struct { repo: struct { id: workflow.RepoId } },
    head: struct { ref: []const u8, repo: struct { id: workflow.RepoId } },
};

// Returned rows live in the caller's poll arena.
pub fn sample(a: std.mem.Allocator, reader: anytype, pr: watch.PrKey, head: watch.Digest, root: Value, state: *State, tracker: *const watch.AttemptTracker) !Sample {
    state.selectHead(head);
    const pull = decode(WirePull, a, root) orelse return partial;
    if (pull.number != pr.number) return partial;
    const watched: workflow.Pull = .{ .key = .{ .base_repo = pull.base.repo.id, .number = pull.number }, .source_repo = pull.head.repo.id, .source_ref = pull.head.ref, .head = head };
    var discovered: []workflow.Run = &.{};
    var list_complete = false;
    var expected: ?usize = null;
    var count: usize = 0;
    for (1..watch.observation_page_limit + 1) |page| {
        const reply = (try reader.read(.{ .rest = .{ .runs = .{ .head = head, .page = @intCast(page) } } })) orelse return partial;
        const total = integer(field(reply.value, "total_count")) orelse return partial;
        const rows = array(field(reply.value, "workflow_runs")) orelse return partial;
        if (total > max_rows or rows.len > watch.observation_page_size or count + rows.len > total) return partial;
        if (expected) |prior| {
            if (prior != total) return partial;
        } else {
            discovered = try a.alloc(workflow.Run, @intCast(total));
            expected = total;
        }
        const more = nextPage(reply.link, page) orelse return partial;
        if (more != (count + rows.len < total) or (more and rows.len != watch.observation_page_size)) return partial;
        for (rows) |row| {
            const run = (workflow.Run.parse(a, row) catch return partial) orelse return partial;
            if (!std.mem.eql(u8, &run.head, &head)) return partial;
            for (discovered[0..count]) |existing| if (existing.attempt.key.run == run.attempt.key.run) return partial;
            discovered[count] = run;
            count += 1;
        }
        if (!more) {
            list_complete = true;
            break;
        }
    }
    if (!list_complete) return partial;
    var evidence: ?workflow.Evidence = null;
    const current = try a.alloc(workflow.Attempt, count);
    var current_len: usize = 0;
    for (discovered[0..count]) |run| {
        if (run.base_repo != watched.key.base_repo or run.source_repo != watched.source_repo or
            @backingInt(watched.key.base_repo) == 0 or @backingInt(watched.source_repo) == 0 or
            run.source_ref == null or !std.mem.eql(u8, run.source_ref.?, watched.source_ref)) continue;
        const identity = Identity.of(run, watched);
        const saved = state.identity(identity.run);
        if (saved) |known| {
            if (known.revoked) continue;
            if (!std.meta.eql(known, identity) or (run.associations.len != 0 and run.attribute(watched, .{}) == null)) {
                state.revoke(identity.run);
                continue;
            }
        }
        if (saved != null and run.associations.len == 0) {
            current[current_len] = run.attempt;
            current_len += 1;
            continue;
        }
        if (run.associations.len == 0 and run.suite != null and evidence == null) {
            const links = try rollup(a, reader, watched);
            evidence = .{};
            if (links) |rows| if (rows.len != 0) {
                evidence = .{ .rollup = rows, .candidates = if (try candidates(a, reader, watched, pull.head.repo.owner.login)) |items| .{ .complete = items } else .partial };
            };
        }
        if (run.attribute(watched, evidence orelse .{})) |attempt| {
            state.remember(identity);
            current[current_len] = attempt;
            current_len += 1;
        }
    }
    const plan = tracker.plan(head, .complete, current[0..current_len]) catch return partial;
    const due = plan.due();
    const exact = try a.alloc(workflow.Attempt, @min(due.len, exact_limit));
    var exact_len: usize = 0;
    // Rotate the first retry across polls. A perpetually unavailable attempt cannot monopolize this lane.
    for (0..exact.len) |offset| {
        const key = due[(state.rotation +% offset) % due.len];
        const identity = state.identity(key.run) orelse continue;
        if (identity.revoked) continue;
        const reply = (try reader.read(.{ .rest = .{ .exact_attempt = key } })) orelse continue;
        const prior = (workflow.Run.parse(a, reply.value) catch continue) orelse continue;
        if (!std.meta.eql(prior.attempt.key, key) or prior.attempt.status != .completed or
            prior.base_repo == null or prior.source_repo == null or prior.source_ref == null or
            !std.meta.eql(identity, Identity.of(prior, watched))) continue;
        if (prior.associations.len != 0 and prior.attribute(watched, .{}) == null) continue;
        exact[exact_len] = prior.attempt;
        exact_len += 1;
    }
    state.rotation +%= exact_limit;
    return .{ .coverage = .complete, .current = current[0..current_len], .exact = exact[0..exact_len] };
}

fn candidates(a: std.mem.Allocator, reader: anytype, watched: workflow.Pull, owner: []const u8) !?[]const workflow.Candidate {
    var result: []workflow.Candidate = &.{};
    var len: usize = 0;
    for (1..watch.observation_page_limit + 1) |page| {
        const reply = (try reader.read(.{ .rest = .{ .candidates = .{ .source_owner = owner, .source_ref = watched.source_ref, .page = @intCast(page) } } })) orelse return null;
        const rows = array(reply.value) orelse return null;
        if (rows.len > watch.observation_page_size) return null;
        const more = nextPage(reply.link, page) orelse return null;
        if (more and rows.len != watch.observation_page_size) return null;
        if (page == 1) result = try a.alloc(workflow.Candidate, if (rows.len == watch.observation_page_size) max_rows else rows.len);
        for (rows) |row| {
            const p = decode(CandidatePull, a, row) orelse return null;
            if (p.number == 0 or p.base.repo.id != watched.key.base_repo or @backingInt(p.head.repo.id) == 0 or !std.mem.eql(u8, p.head.ref, watched.source_ref)) return null;
            for (result[0..len]) |existing| if (existing.pull.number == p.number) return null;
            // Current closed_at cannot exclude a competitor that was reopened between observations.
            result[len] = .{ .pull = .{ .base_repo = p.base.repo.id, .number = p.number }, .source_repo = p.head.repo.id, .source_ref = watched.source_ref, .created_at = workflow.Timestamp.parse(p.created_at) catch return null, .final_closed_at = null };
            len += 1;
        }
        if (!more and rows.len < watch.observation_page_size) return result[0..len];
        // Probe one more page after a full page even when Link was omitted.
    }
    return null;
}

fn rollup(a: std.mem.Allocator, reader: anytype, watched: workflow.Pull) !?[]const workflow.RollupLink {
    var result: []workflow.RollupLink = &.{};
    var len: usize = 0;
    var cursors: [watch.observation_page_limit][]const u8 = undefined;
    var after: ?[]const u8 = null;
    var expected: ?u64 = null;
    var count: usize = 0;
    for (1..watch.observation_page_limit + 1) |page| {
        const reply = (try reader.read(.{ .rollup = .{ .page = @intCast(page), .after = after } })) orelse return null;
        if (field(reply.value, "errors") != .null) return null;
        const pull = field(field(field(reply.value, "data"), "repository"), "pullRequest");
        if (integer(field(pull, "number")) != watched.key.number or !matchesHead(field(pull, "headRefOid"), watched.head)) return null;
        const status = field(pull, "statusCheckRollup");
        if (!matchesHead(field(field(status, "commit"), "oid"), watched.head)) return null;
        const contexts = field(status, "contexts");
        const total = integer(field(contexts, "totalCount")) orelse return null;
        const rows = array(field(contexts, "nodes")) orelse return null;
        if (total > max_rows or rows.len > watch.observation_page_size or count + rows.len > total) return null;
        if (expected) |prior| {
            if (prior != total) return null;
        } else {
            result = try a.alloc(workflow.RollupLink, @intCast(total));
            expected = total;
        }
        count += rows.len;
        for (rows) |row| {
            const name = field(row, "__typename");
            if (name != .string) return null;
            if (std.mem.eql(u8, name.string, "StatusContext")) continue;
            if (!std.mem.eql(u8, name.string, "CheckRun")) return null;
            const suite = field(row, "checkSuite");
            if (suite != .object) return null;
            const run = suite.object.get("workflowRun") orelse return null;
            if (run == .null) continue;
            const suite_id = integer(field(suite, "databaseId")) orelse return null;
            const run_id = integer(field(run, "databaseId")) orelse return null;
            if (suite_id == 0 or run_id == 0) return null;
            result[len] = .{ .pull = watched.key, .head = watched.head, .run = @fromBackingInt(run_id), .suite = @fromBackingInt(suite_id) };
            len += 1;
        }
        const info = field(contexts, "pageInfo");
        const more = field(info, "hasNextPage");
        if (more != .bool or more.bool != (count < total)) return null;
        if (!more.bool) return result[0..len];
        const cursor = field(info, "endCursor");
        if (rows.len == 0 or cursor != .string or cursor.string.len == 0) return null;
        for (cursors[0 .. page - 1]) |prior| if (std.mem.eql(u8, prior, cursor.string)) return null;
        cursors[page - 1] = cursor.string;
        after = cursor.string;
    }
    return null;
}

fn decode(comptime T: type, a: std.mem.Allocator, value: Value) ?T {
    return std.json.parseFromValueLeaky(T, a, value, .{ .ignore_unknown_fields = true }) catch null;
}

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn array(value: Value) ?[]const Value {
    return if (value == .array) value.array.items else null;
}

fn integer(value: Value) ?u64 {
    return if (value == .integer) std.math.cast(u64, value.integer) else null;
}

fn matchesHead(value: Value, digest: watch.Digest) bool {
    if (value != .string) return false;
    const actual = workflow.sha(value.string) catch return false;
    return std.mem.eql(u8, &actual, &digest);
}

// Link supplies continuation evidence only. All requests are independently serialized.
fn nextPage(header: ?[]const u8, current: usize) ?bool {
    var entries = std.mem.splitScalar(u8, header orelse return false, ',');
    var next = false;
    var later_last = false;
    while (entries.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " ");
        const end = std.mem.indexOfScalar(u8, entry, '>') orelse return null;
        if (!std.mem.startsWith(u8, entry, "<https://api.github.com/") or end <= "<https://api.github.com/".len) return null;
        const rel = entry[end + 1 ..];
        const is_next = std.mem.eql(u8, rel, "; rel=\"next\"");
        const is_last = std.mem.eql(u8, rel, "; rel=\"last\"");
        if (!is_next and !is_last) {
            if (!std.mem.eql(u8, rel, "; rel=\"prev\"") and !std.mem.eql(u8, rel, "; rel=\"first\"")) return null;
            continue;
        }
        const query = std.mem.indexOfScalar(u8, entry[0..end], '?') orelse return null;
        var parts = std.mem.splitScalar(u8, entry[query + 1 .. end], '&');
        var page: ?usize = null;
        while (parts.next()) |part| {
            if (!std.mem.startsWith(u8, part, "page=")) continue;
            if (page != null) return null;
            page = std.fmt.parseUnsigned(usize, part[5..], 10) catch return null;
        }
        const number = page orelse return null;
        if (is_next) {
            if (next or number != current + 1) return null;
            next = true;
        } else {
            if (number < current) return null;
            later_last = later_last or number > current;
        }
    }
    if (later_last and !next) return null;
    return next;
}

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
const poll_test_run =
    \\{"id":46859965472,"check_suite_id":126726978458,"event":"pull_request","created_at":"2026-11-11T12:00:00Z","repository":{"id":10},"head_repository":{"id":20},"head_branch":"feature","head_sha":"
++ poll_test_sha ++
    \\","pull_requests":[],
;
const poll_test_first = poll_test_run ++ "\"run_attempt\":1,\"status\":\"in_progress\",\"conclusion\":null}";
const poll_test_second = poll_test_run ++ "\"run_attempt\":2,\"status\":\"completed\",\"conclusion\":\"success\"}";
const poll_test_exact = poll_test_run ++ "\"run_attempt\":1,\"status\":\"completed\",\"conclusion\":\"failure\"}";
const poll_test_rollup = "{\"data\":{\"repository\":{\"pullRequest\":{\"number\":2736,\"headRefOid\":\"" ++ poll_test_sha ++ "\",\"statusCheckRollup\":{\"commit\":{\"oid\":\"" ++ poll_test_sha ++ "\"},\"contexts\":{\"totalCount\":1,\"pageInfo\":{\"hasNextPage\":false},\"nodes\":[{\"__typename\":\"CheckRun\",\"checkSuite\":{\"databaseId\":126726978458,\"workflowRun\":{\"databaseId\":46859965472}}}]}}}}}}";

const PollFixture = struct {
    scratch: std.mem.Allocator,
    runs: []const u8 = poll_test_first,
    candidate_rows: []const u8 = "[" ++ poll_test_candidate ++ "]",
    candidate_link: ?[]const u8 = null,
    second_candidate_rows: ?[]const u8 = null,
    exact_response: ?[]const u8 = null,
    calls: [4]usize = @splat(0),

    const Reply = struct { value: Value, link: ?[]const u8 = null };
    pub fn read(self: *PollFixture, request: Read) !?Reply {
        const bytes = switch (request) {
            .rollup => blk: {
                self.calls[1] += 1;
                break :blk poll_test_rollup;
            },
            .rest => |rest| switch (rest) {
                .runs => blk: {
                    self.calls[0] += 1;
                    try std.testing.expectEqual(@as(u8, 1), rest.runs.page);
                    break :blk try std.fmt.allocPrint(self.scratch, "{{\"total_count\":1,\"workflow_runs\":[{s}]}}", .{self.runs});
                },
                .candidates => blk: {
                    self.calls[2] += 1;
                    try std.testing.expectEqualStrings("fork", rest.candidates.source_owner);
                    break :blk if (rest.candidates.page == 1) self.candidate_rows else self.second_candidate_rows orelse return null;
                },
                .exact_attempt => |key| blk: {
                    try std.testing.expectEqual(@as(u64, 46859965472), @backingInt(key.run));
                    try std.testing.expectEqual(@as(u32, 1), @backingInt(key.number));
                    self.calls[3] += 1;
                    break :blk self.exact_response orelse return null;
                },
            },
        };
        return .{ .value = try std.json.parseFromSliceLeaky(Value, self.scratch, bytes, .{}), .link = if (request == .rest and request.rest == .candidates and request.rest.candidates.page == 1) self.candidate_link else null };
    }
};

test "PRW-ACTIONS fetch shares proof, refuses ambiguous histories and resolves only owed exact attempts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pr: watch.PrKey = .{ .owner = "base", .repo = "repo", .number = 2736 };
    const head = try workflow.sha(poll_test_sha);
    const pull = try std.json.parseFromSliceLeaky(Value, a, poll_test_pull, .{});
    var tracker: watch.AttemptTracker = .{};
    var state: State = .{};
    var fixture: PollFixture = .{ .scratch = a };
    const events = try a.create([max_rows]workflow.Attempt);
    for ([_]struct { rows: []const u8, link: ?[]const u8 }{
        .{ .rows = "[" ++ poll_test_candidate ++ "," ++ poll_test_competitor ++ "]", .link = null },
        .{ .rows = "[" ++ poll_test_candidate ++ "]", .link = "<https://api.github.com/repositories/10/pulls?page=2>; rel=\"next\"" },
    }) |scenario| {
        fixture.candidate_rows = scenario.rows;
        fixture.candidate_link = scenario.link;
        const ambiguous = try sample(a, &fixture, pr, head, pull, &state, &tracker);
        try std.testing.expectEqual(@as(usize, 0), ambiguous.current.len);
    }
    var page = std.Io.Writer.Allocating.init(a);
    defer page.deinit();
    try page.writer.writeAll("[" ++ poll_test_candidate);
    for (1..watch.observation_page_size) |index| {
        try page.writer.print(",{{\"number\":{d},\"created_at\":\"2026-11-12T12:00:00Z\",\"base\":{{\"repo\":{{\"id\":10}}}},\"head\":{{\"ref\":\"feature\",\"repo\":{{\"id\":20}}}}}}", .{index});
    }
    try page.writer.writeByte(']');
    fixture.candidate_rows = page.written();
    fixture.candidate_link = "<https://api.github.com/repositories/10/pulls?page=2>; rel=\"next\"";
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
