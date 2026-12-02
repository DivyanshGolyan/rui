const std = @import("std");
const watch = @import("github_pr_watch.zig");
const workflow = @import("github_workflow_attempt.zig");
const rest_link = @import("github_rest_link.zig");
const requests = @import("github_workflow_requests.zig");

pub const Read = requests.Read;
const Value = std.json.Value;
const max_rows = watch.observation_page_size * watch.observation_page_limit;
const exact_limit = 3;
pub const State = struct {
    head: ?watch.Digest = null,
    confirmed: [max_rows]workflow.Identity = undefined,
    len: usize = 0,
    rotation: usize = 0,

    pub fn init(self: *State) void {
        self.reset(null);
    }

    pub fn selectHead(self: *State, head: watch.Digest) void {
        if (self.head == null or !std.mem.eql(u8, &self.head.?, &head)) self.reset(head);
    }

    fn reset(self: *State, head: ?watch.Digest) void {
        self.head = head;
        self.len = 0;
        self.rotation = 0;
    }

    fn identity(self: *const State, run: workflow.RunId) ?workflow.Identity {
        for (self.confirmed[0..self.len]) |entry| if (entry.run == run) return entry;
        return null;
    }

    fn revoke(self: *State, run: workflow.RunId) void {
        for (self.confirmed[0..self.len]) |*entry| if (entry.run == run) {
            entry.transition(.contradicted);
            return;
        };
    }

    fn remember(self: *State, entry: workflow.Identity) void {
        for (self.confirmed[0..self.len]) |*saved| if (saved.run == entry.run) {
            saved.* = entry;
            return;
        };
        if (self.len == self.confirmed.len) return;
        self.confirmed[self.len] = entry;
        self.len += 1;
    }

    fn admit(self: *State, run: workflow.Run, attribution: workflow.Attribution, incomplete: *bool) ?workflow.Attempt {
        switch (attribution) {
            .attributed => |confirmed| {
                self.remember(confirmed);
                return run.attempt;
            },
            .unavailable => incomplete.* = true,
            .conflict => self.revoke(run.attempt.key.run),
            .rejected => {},
        }
        return null;
    }

    fn isRevoked(self: *const State, run: workflow.RunId) bool {
        return if (self.identity(run)) |saved| saved.isRevoked() else false;
    }

    fn retainAttributed(self: *const State, rows: []workflow.Attempt) usize {
        var kept: usize = 0;
        for (rows) |attempt| {
            if (self.isRevoked(attempt.key.run)) continue;
            rows[kept] = attempt;
            kept += 1;
        }
        return kept;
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
    const pull = (try decode(WirePull, a, root)) orelse return partial;
    if (pull.number != pr.number) return partial;
    const watched: workflow.Pull = .{ .key = .{ .base_repo = pull.base.repo.id, .number = pull.number }, .source_repo = pull.head.repo.id, .source_ref = pull.head.ref, .head = head };
    var discovered: []workflow.Run = &.{};
    var list_complete = false;
    var expected: ?usize = null;
    var count: usize = 0;
    for (1..watch.observation_page_limit + 1) |page| {
        const request: requests.Rest = .{ .runs = .{ .head = head, .page = @intCast(page) } };
        const reply = (try reader.read(.{ .rest = request })) orelse return partial;
        const total = integer(field(reply.value, "total_count")) orelse return partial;
        const rows = array(field(reply.value, "workflow_runs")) orelse return partial;
        if (total > max_rows or rows.len > watch.observation_page_size or count + rows.len > total) return partial;
        if (expected) |prior| {
            if (prior != total) return partial;
        } else {
            discovered = try a.alloc(workflow.Run, @intCast(total));
            expected = total;
        }
        const more = (try nextPage(a, reply.link, request, pr, watched.key.base_repo, page)) orelse return partial;
        if (more != (count + rows.len < total) or (more and rows.len != watch.observation_page_size)) return partial;
        for (rows) |row| {
            const run = (workflow.Run.parse(a, row) catch |err| switch (err) {
                error.InvalidResponse => return partial,
                error.OutOfMemory => return err,
            }) orelse return partial;
            if (!run.matchesHead(head)) return partial;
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
    var proof: Proof = .{ .pr = pr };
    var attribution_incomplete = false;
    const current = try a.alloc(workflow.Attempt, count);
    var current_len: usize = 0;
    for (discovered[0..count]) |run| {
        const attribution = try proof.attribute(a, reader, run, watched, pull.head.repo.owner.login, state.identity(run.attempt.key.run));
        if (state.admit(run, attribution, &attribution_incomplete)) |attempt| {
            current[current_len] = attempt;
            current_len += 1;
        }
    }
    // A proof gap withholds only the affected rows. Discovery still supports exact retries.
    const due_storage = try a.alloc(workflow.Attempt.Key, tracker.dueKeyCapacity(head));
    const due = tracker.dueKeys(head, .complete, current[0..current_len], due_storage) catch return partial;
    const exact = try a.alloc(workflow.Attempt, @min(due.len, exact_limit));
    var exact_len: usize = 0;
    // Rotate the first retry across polls. A perpetually unavailable attempt cannot monopolize this lane.
    for (0..exact.len) |offset| {
        const key = due[(state.rotation +% offset) % due.len];
        const identity = state.identity(key.run) orelse continue;
        if (identity.isRevoked()) continue;
        const reply = (try reader.read(.{ .rest = .{ .exact_attempt = key } })) orelse continue;
        // An invalid or mismatched exact response leaves this attempt due for retry.
        const prior = (workflow.Run.parse(a, reply.value) catch |err| switch (err) {
            error.InvalidResponse => continue,
            error.OutOfMemory => return err,
        }) orelse continue;
        if (!std.meta.eql(prior.attempt.key, key) or prior.attempt.status != .completed) continue;
        const attribution = try proof.attribute(a, reader, prior, watched, pull.head.repo.owner.login, identity);
        if (state.admit(prior, attribution, &attribution_incomplete)) |attempt| {
            exact[exact_len] = attempt;
            exact_len += 1;
        }
    }
    // An exact reply can contradict an attribution tentatively accepted above.
    current_len = state.retainAttributed(current[0..current_len]);
    exact_len = state.retainAttributed(exact[0..exact_len]);
    state.rotation +%= exact_limit;
    return .{ .coverage = .complete, .attribution_incomplete = attribution_incomplete, .current = current[0..current_len], .exact = exact[0..exact_len] };
}

const Proof = struct {
    pr: watch.PrKey,
    evidence: workflow.Evidence = .{},
    rollup_read: bool = false,
    candidates_read: bool = false,

    fn attribute(self: *Proof, a: std.mem.Allocator, reader: anytype, run: workflow.Run, watched: workflow.Pull, owner: []const u8, saved: ?workflow.Identity) !workflow.Attribution {
        var decision = run.attribute(watched, saved, self.evidence);
        if (decision == .unavailable and decision.unavailable == .rollup and !self.rollup_read) {
            self.rollup_read = true;
            self.evidence.rollup = try rollup(a, reader, watched);
            decision = run.attribute(watched, saved, self.evidence);
        }
        if (decision == .unavailable and decision.unavailable == .candidates and !self.candidates_read) {
            self.candidates_read = true;
            if (try candidates(a, reader, self.pr, watched, owner)) |items| self.evidence.candidates = .{ .complete = items };
            decision = run.attribute(watched, saved, self.evidence);
        }
        return decision;
    }
};

fn candidates(a: std.mem.Allocator, reader: anytype, pr: watch.PrKey, watched: workflow.Pull, owner: []const u8) !?[]const workflow.Candidate {
    var result: []workflow.Candidate = &.{};
    var len: usize = 0;
    for (1..watch.observation_page_limit + 1) |page| {
        const request: requests.Rest = .{ .candidates = .{ .source_owner = owner, .source_ref = watched.source_ref, .page = @intCast(page) } };
        const reply = (try reader.read(.{ .rest = request })) orelse return null;
        const rows = array(reply.value) orelse return null;
        if (rows.len > watch.observation_page_size) return null;
        const more = (try nextPage(a, reply.link, request, pr, watched.key.base_repo, page)) orelse return null;
        if (more and rows.len != watch.observation_page_size) return null;
        if (page == 1) result = try a.alloc(workflow.Candidate, if (rows.len == watch.observation_page_size) max_rows else rows.len);
        for (rows) |row| {
            const p = (try decode(CandidatePull, a, row)) orelse return null;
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

fn decode(comptime T: type, a: std.mem.Allocator, value: Value) error{OutOfMemory}!?T {
    // A malformed document invalidates its collection. Allocation failure reaches the poll boundary.
    return std.json.parseFromValueLeaky(T, a, value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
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
fn nextPage(a: std.mem.Allocator, header: ?[]const u8, request: requests.Rest, pr: watch.PrKey, base_repo: workflow.RepoId, current: usize) !?bool {
    if (header == null) return false;
    const path = request.path(a, pr) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer a.free(path);
    const query_start = std.mem.indexOfScalar(u8, path, '?') orelse return null;
    const named = path[0..query_start];
    const repo_end = "/repos/".len + pr.owner.len + 1 + pr.repo.len;
    var canonical_buffer: ["/repositories/".len + 20]u8 = undefined;
    const canonical = std.fmt.bufPrint(&canonical_buffer, "/repositories/{d}", .{@backingInt(base_repo)}) catch unreachable;
    const operation = named[repo_end..];
    var entries: rest_link.Iterator = .{ .remaining = header };
    var next = false;
    var later_last = false;
    while (entries.next() catch return null) |entry| {
        const query = std.mem.indexOfScalar(u8, entry.target, '?') orelse return null;
        const endpoint = entry.target[0..query];
        const repo = std.mem.cutSuffix(u8, endpoint, operation) orelse return null;
        const named_repo = std.mem.cutPrefix(u8, repo, "/repos/");
        const same_repo = if (named_repo) |name|
            std.ascii.eqlIgnoreCase(name, named["/repos/".len..repo_end])
        else
            @backingInt(base_repo) != 0 and std.mem.eql(u8, repo, canonical);
        if (!same_repo) return null;
        const number = matchingPage(entry.target[query + 1 ..], path[query_start + 1 ..]) orelse return null;
        switch (entry.relation) {
            .next => {
                if (next or number != current + 1) return null;
                next = true;
            },
            .last => {
                if (number < current) return null;
                later_last = later_last or number > current;
            },
            .prev, .first => {},
        }
    }
    if (later_last and !next) return null;
    return next;
}

fn matchingPage(query: []const u8, expected: []const u8) ?usize {
    var parts = std.mem.splitScalar(u8, query, '&');
    var page: ?usize = null;
    var seen: u8 = 0;
    while (parts.next()) |part| {
        if (std.mem.startsWith(u8, part, "page=")) {
            if (page != null) return null;
            page = rest_link.pageNumber(usize, part[5..]) orelse return null;
            continue;
        }
        var filters = std.mem.splitScalar(u8, expected, '&');
        var mask: u8 = 1;
        while (filters.next()) |filter| : (mask <<= 1) {
            if (std.mem.startsWith(u8, filter, "page=")) continue;
            if (!matchingFilter(part, filter)) continue;
            if (seen & mask != 0) return null;
            seen |= mask;
            break;
        } else return null;
    }
    // With page excluded, every remaining expected parameter has an ampersand.
    return if (@popCount(seen) == std.mem.count(u8, expected, "&")) page else null;
}

fn matchingFilter(actual: []const u8, expected: []const u8) bool {
    const head = "head=";
    if (!std.mem.startsWith(u8, expected, head)) return std.mem.eql(u8, actual, expected);
    if (!std.mem.startsWith(u8, actual, head)) return false;
    // GitHub can re-encode the head owner/ref value when it generates a Link.
    var actual_value = actual[head.len..];
    var expected_value = expected[head.len..];
    while (actual_value.len != 0 and expected_value.len != 0) {
        const actual_byte = queryByte(&actual_value) orelse return false;
        const expected_byte = queryByte(&expected_value) orelse return false;
        if (actual_byte != expected_byte) return false;
    }
    return actual_value.len == 0 and expected_value.len == 0;
}

fn queryByte(value: *[]const u8) ?u8 {
    const first = value.*[0];
    value.* = value.*[1..];
    if (first != '%') return if (first == '+') ' ' else first;
    if (value.*.len < 2) return null;
    const high = std.fmt.charToDigit(value.*[0], 16) catch return null;
    const low = std.fmt.charToDigit(value.*[1], 16) catch return null;
    value.* = value.*[2..];
    return high * 16 + low;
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
const poll_test_run_identity =
    \\,"check_suite_id":126726978458,"event":"pull_request","created_at":"2026-11-11T12:00:00Z","repository":{"id":10},"head_repository":{"id":20},"head_branch":"feature","head_sha":"
;
const poll_test_run = "{\"id\":46859965472" ++ poll_test_run_identity ++ poll_test_sha ++ "\",\"pull_requests\":[],";
const poll_test_other = "{\"id\":46859965473" ++ poll_test_run_identity ++ poll_test_sha ++ "\",\"pull_requests\":[],\"run_attempt\":1,\"status\":\"queued\",\"conclusion\":null}";
fn pollTestAssociation(comptime number: []const u8) []const u8 {
    return "{\"id\":46859965472" ++ poll_test_run_identity ++ poll_test_sha ++
        "\",\"pull_requests\":[{\"number\":" ++ number ++ ",\"base\":{\"repo\":{\"id\":10}},\"head\":{\"repo\":{\"id\":20},\"ref\":\"feature\",\"sha\":\"" ++ poll_test_sha ++ "\"}}],";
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
                    try std.testing.expectEqual(@as(u64, 46859965472), @backingInt(key.run));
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
    const pull = try std.json.parseFromSliceLeaky(Value, a, poll_test_pull, .{});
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
    const pull = try std.json.parseFromSliceLeaky(Value, a, poll_test_pull, .{});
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
    const pull = try std.json.parseFromSliceLeaky(Value, a, poll_test_pull, .{});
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

test "PRW-ACTIONS contradictory matching list or exact replies revoke prior corroboration" {
    const watched: watch.PrKey = .{ .owner = "base", .repo = "repo", .number = 2736 };
    const head = try workflow.sha(poll_test_sha);
    for ([_]bool{ false, true }) |from_exact| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const pull = try std.json.parseFromSliceLeaky(Value, a, poll_test_pull, .{});
        const tracker = try a.create(watch.AttemptTracker);
        tracker.init();
        const state = try a.create(State);
        state.init();
        var fixture: PollFixture = .{ .scratch = a };
        const first = try sample(a, &fixture, watched, head, pull, state, tracker);
        try std.testing.expectEqual(@as(usize, 1), first.current.len);
        var events: [2]workflow.Attempt = undefined;
        _ = try tracker.observe(head, first.coverage, first.current, first.exact, &events);

        fixture.calls = @splat(0);
        const wrong_link = comptime pollTestAssociation("2737");
        fixture.runs = if (from_exact) poll_test_second else wrong_link ++ "\"run_attempt\":2,\"status\":\"completed\",\"conclusion\":\"success\"}";
        fixture.exact_response = if (from_exact) wrong_link ++ "\"run_attempt\":1,\"status\":\"completed\",\"conclusion\":\"failure\"}" else null;
        const contradicted = try sample(a, &fixture, watched, head, pull, state, tracker);
        try std.testing.expectEqual(@as(usize, if (from_exact) 1 else 0), fixture.calls[3]);
        try std.testing.expectEqual(@as(usize, 0), contradicted.current.len);
        try std.testing.expectEqual(@as(usize, 0), contradicted.exact.len);

        fixture.calls = @splat(0);
        fixture.runs = poll_test_second;
        fixture.exact_response = poll_test_exact;
        const withheld = try sample(a, &fixture, watched, head, pull, state, tracker);
        try std.testing.expectEqual(@as(usize, 0), withheld.current.len);
        try std.testing.expectEqual(@as(usize, 0), withheld.exact.len);
        try std.testing.expectEqual([4]usize{ 1, 0, 0, 0 }, fixture.calls);
    }
}
