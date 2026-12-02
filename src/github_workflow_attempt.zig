const std = @import("std");
pub const Digest = [20]u8;
pub const Coverage = enum { complete, partial };

pub const RunId = enum(u64) { _ };
pub const SuiteId = enum(u64) { _ };
pub const RepoId = enum(u64) { _ };
pub const AttemptNumber = enum(u32) { _ };
pub const Timestamp = enum(u64) {
    _,

    pub fn parse(text: []const u8) error{InvalidResponse}!Timestamp {
        if (text.len != 20) return error.InvalidResponse;
        var value: u64 = 0;
        for (text, "0000-00-00T00:00:00Z") |byte, pattern| {
            if (pattern == '0') {
                if (!std.ascii.isDigit(byte)) return error.InvalidResponse;
                value = value * 10 + (byte - '0');
            } else if (byte != pattern) return error.InvalidResponse;
        }
        const year: u16 = @intCast(value / 10_000_000_000);
        const month = value / 100_000_000 % 100;
        if (year == 0 or month == 0 or month > 12) return error.InvalidResponse;
        const month_days = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        const leap = year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
        const days = month_days[month - 1] + @as(u8, @intFromBool(month == 2 and leap));
        const day = value / 1_000_000 % 100;
        if (day == 0 or day > days or
            value / 10_000 % 100 > 23 or value / 100 % 100 > 59 or value % 100 > 59) return error.InvalidResponse;
        return @fromBackingInt(@intCast(value));
    }
};

pub const Attempt = struct {
    pub const Key = struct { run: RunId, number: AttemptNumber };
    pub const Status = enum { requested, waiting, pending, queued, in_progress, completed };
    pub const Conclusion = enum { action_required, cancelled, failure, neutral, skipped, stale, startup_failure, success, timed_out };

    key: Key,
    status: Status,
    conclusion: ?Conclusion,
};

pub const Pull = struct {
    pub const Key = struct { base_repo: RepoId, number: u64 };

    key: Key,
    source_repo: RepoId,
    source_ref: []const u8,
    head: Digest,
};

pub const RollupLink = struct { pull: Pull.Key, head: Digest, run: RunId, suite: SuiteId };

pub const Candidate = struct {
    pull: Pull.Key,
    source_repo: RepoId,
    source_ref: []const u8,
    created_at: Timestamp,
    // A final close bounds plausibility. A later reopen invalidates that bound.
    final_closed_at: ?Timestamp,
};

pub const Evidence = struct {
    rollup: ?[]const RollupLink = null,
    // Complete means an all-state lookup of this source ref and base repo was
    // exhausted, including rows whose current head has moved. Missing identity
    // or uncertain historical coverage must be represented as partial.
    candidates: union(Coverage) { complete: []const Candidate, partial: void } = .partial,
};

pub const Identity = struct {
    const Provenance = enum { explicit, proven, revoked };

    run: RunId,
    digest: [32]u8,
    provenance: Provenance = .explicit,

    pub fn isRevoked(self: Identity) bool {
        return self.provenance == .revoked;
    }

    pub fn transition(self: *Identity, event: enum { corroborated, contradicted }) void {
        if (self.isRevoked()) return;
        self.provenance = switch (event) {
            .corroborated => .proven,
            .contradicted => .revoked,
        };
    }

    fn of(run: Run, watched: Pull) Identity {
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(std.mem.asBytes(&run.base_repo.?));
        hash.update(std.mem.asBytes(&run.source_repo.?));
        hash.update(std.mem.asBytes(&run.created_at));
        const suite = run.suite orelse @as(SuiteId, @fromBackingInt(0));
        hash.update(std.mem.asBytes(&suite));
        hash.update(&run.head);
        hash.update(std.mem.asBytes(&watched.key.number));
        hash.update(run.source_ref.?);
        return .{ .run = run.attempt.key.run, .digest = hash.finalResult() };
    }
};

pub const Attribution = union(enum) {
    attributed: Identity,
    unavailable: enum { rollup, candidates },
    rejected,
    conflict,
};

const Repo = struct { id: RepoId };
const WirePull = struct {
    number: u64,
    base: struct { repo: ?Repo },
    head: struct { repo: ?Repo, ref: []const u8, sha: []const u8 },
};
const WireRun = struct {
    id: RunId,
    run_attempt: AttemptNumber,
    check_suite_id: ?SuiteId = null,
    created_at: []const u8,
    repository: ?Repo = null,
    head_repository: ?Repo = null,
    head_branch: ?[]const u8,
    head_sha: []const u8,
    pull_requests: []const WirePull,
    status: []const u8,
    conclusion: ?[]const u8,
};

pub const Run = struct {
    attempt: Attempt,
    suite: ?SuiteId,
    base_repo: ?RepoId,
    source_repo: ?RepoId,
    source_ref: ?[]const u8,
    head: Digest,
    created_at: Timestamp,
    associations: []const Pull,

    /// Normalizes one Actions list row or exact-attempt response. The caller
    /// supplies scratch allocation and retains the parsed JSON through attribution.
    pub fn parse(scratch: std.mem.Allocator, row: std.json.Value) error{ InvalidResponse, OutOfMemory }!?Run {
        if (row != .object) return error.InvalidResponse;
        const event = row.object.get("event") orelse return error.InvalidResponse;
        if (event != .string) return error.InvalidResponse;
        if (!std.mem.eql(u8, event.string, "pull_request")) return null;
        const wire = std.json.parseFromValueLeaky(WireRun, scratch, row, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidResponse,
        };
        const status = std.meta.stringToEnum(Attempt.Status, wire.status) orelse return error.InvalidResponse;
        const conclusion = if (wire.conclusion) |text|
            std.meta.stringToEnum(Attempt.Conclusion, text) orelse return error.InvalidResponse
        else
            null;
        if (@backingInt(wire.id) == 0 or @backingInt(wire.run_attempt) == 0 or
            (status == .completed) != (conclusion != null)) return error.InvalidResponse;
        const associations = try scratch.alloc(Pull, wire.pull_requests.len);
        for (wire.pull_requests, associations) |link, *out| {
            out.* = .{
                .key = .{ .base_repo = (link.base.repo orelse return error.InvalidResponse).id, .number = link.number },
                .source_repo = (link.head.repo orelse return error.InvalidResponse).id,
                .source_ref = link.head.ref,
                .head = try sha(link.head.sha),
            };
        }
        return .{
            .attempt = .{ .key = .{ .run = wire.id, .number = wire.run_attempt }, .status = status, .conclusion = conclusion },
            .suite = wire.check_suite_id,
            .base_repo = if (wire.repository) |repo| repo.id else null,
            .source_repo = if (wire.head_repository) |repo| repo.id else null,
            .source_ref = wire.head_branch,
            .head = try sha(wire.head_sha),
            .created_at = try Timestamp.parse(wire.created_at),
            .associations = associations,
        };
    }

    pub fn matchesHead(self: Run, head: Digest) bool {
        return std.mem.eql(u8, &self.head, &head);
    }

    pub fn attribute(self: Run, watched: Pull, saved: ?Identity, evidence: Evidence) Attribution {
        const source_ref = self.source_ref orelse return .rejected;
        if (watched.key.number == 0 or @backingInt(watched.key.base_repo) == 0 or @backingInt(watched.source_repo) == 0 or
            self.base_repo != watched.key.base_repo or self.source_repo != watched.source_repo or
            !sourceBranch(source_ref) or !sameRef(source_ref, watched.source_ref) or !self.matchesHead(watched.head)) return .rejected;

        var identity = Identity.of(self, watched);
        if (saved) |known| {
            if (known.isRevoked()) return .rejected;
            // A reply for another immutable identity is not evidence about this run.
            if (known.run != identity.run or !std.mem.eql(u8, &known.digest, &identity.digest)) return .rejected;
            identity = known;
        }

        if (self.associations.len != 0) {
            for (self.associations) |link| {
                if (!std.meta.eql(link.key, watched.key) or link.source_repo != watched.source_repo or
                    !sameRef(link.source_ref, source_ref) or !std.mem.eql(u8, &link.head, &watched.head)) return .conflict;
            }
            return .{ .attributed = identity };
        }

        const suite = self.suite orelse return .rejected;
        if (@backingInt(suite) == 0) return .rejected;
        if (identity.provenance == .proven) return .{ .attributed = identity };
        for (evidence.rollup orelse return .{ .unavailable = .rollup }) |link| {
            if (std.meta.eql(link.pull, watched.key) and std.mem.eql(u8, &link.head, &watched.head) and
                link.run == self.attempt.key.run and link.suite == suite) break;
        } else return .rejected;

        const candidates = switch (evidence.candidates) {
            .partial => return .{ .unavailable = .candidates },
            .complete => |rows| rows,
        };
        const created = @backingInt(self.created_at);
        var matched = false;
        for (candidates) |row| {
            if (row.pull.base_repo != watched.key.base_repo or row.source_repo != watched.source_repo or !sameRef(row.source_ref, source_ref)) continue;
            if (@backingInt(row.created_at) > created) continue;
            // Equal timestamps have only second precision, so a close in that
            // second still competes for attribution.
            if (row.final_closed_at) |closed| if (@backingInt(closed) < created) continue;
            if (!std.meta.eql(row.pull, watched.key)) return .rejected;
            matched = true;
        }
        if (!matched) return .rejected;
        identity.transition(.corroborated);
        return .{ .attributed = identity };
    }
};

pub fn sha(text: []const u8) error{InvalidResponse}!Digest {
    var digest: Digest = undefined;
    if (text.len != 2 * digest.len) return error.InvalidResponse;
    _ = std.fmt.hexToBytes(&digest, text) catch return error.InvalidResponse;
    return digest;
}

fn sameRef(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn sourceBranch(ref: []const u8) bool {
    return ref.len != 0 and !std.mem.startsWith(u8, ref, "refs/") and !std.mem.startsWith(u8, ref, "gh-readonly-queue/");
}

const incident_sha = "0123456789abcdef0123456789abcdef01234567";
const incident_run: RunId = @fromBackingInt(@intCast(46859965472));
const incident_suite: SuiteId = @fromBackingInt(@intCast(126726978458));
const incident_base: RepoId = @fromBackingInt(@intCast(10));
const incident_fork: RepoId = @fromBackingInt(@intCast(20));
const incident_pr: Pull.Key = .{ .base_repo = incident_base, .number = 2736 };

fn fixtureRun(scratch: std.mem.Allocator, options: struct {
    number: u32 = 1,
    status: []const u8 = "completed",
    conclusion_json: []const u8 = "\"failure\"",
    event: []const u8 = "pull_request",
    source_ref: []const u8 = "source/topic",
    source_repo_json: []const u8 = "{\"id\":20}",
    base_repo_json: []const u8 = "{\"id\":10}",
    links_json: []const u8 = "[]",
    head_sha: []const u8 = incident_sha,
}) !?Run {
    // Reconstructed from the sanitized #2736 incident. Repository IDs, SHA and
    // branch are fixture values. The run and suite are the observed identities.
    const json = try std.fmt.allocPrint(scratch,
        \\{{"id":46859965472,"run_attempt":{d},"check_suite_id":126726978458,
        \\ "event":"{s}","created_at":"2026-12-01T12:00:00Z",
        \\ "repository":{s},"head_repository":{s},"head_branch":"{s}",
        \\ "head_sha":"{s}","pull_requests":{s},"status":"{s}","conclusion":{s},
        \\ "name":"untrusted delivery text"}}
    , .{ options.number, options.event, options.base_repo_json, options.source_repo_json, options.source_ref, options.head_sha, options.links_json, options.status, options.conclusion_json });
    const row = try std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{});
    return Run.parse(scratch, row);
}

test "PRW-ACTIONS normalize attempt identity and independent status and conclusion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    for ([_]struct {
        number: u32,
        status: Attempt.Status,
        conclusion_json: []const u8,
        conclusion: ?Attempt.Conclusion,
    }{
        .{ .number = 1, .status = .in_progress, .conclusion_json = "null", .conclusion = null },
        .{ .number = 1, .status = .completed, .conclusion_json = "\"failure\"", .conclusion = .failure },
        .{ .number = 2, .status = .completed, .conclusion_json = "\"success\"", .conclusion = .success },
        .{ .number = 3, .status = .completed, .conclusion_json = "\"cancelled\"", .conclusion = .cancelled },
    }) |case| {
        const run = (try fixtureRun(scratch, .{ .number = case.number, .status = @tagName(case.status), .conclusion_json = case.conclusion_json })).?;
        try std.testing.expectEqualDeep(Attempt{
            .key = .{ .run = incident_run, .number = @fromBackingInt(@intCast(case.number)) },
            .status = case.status,
            .conclusion = case.conclusion,
        }, run.attempt);
    }
    try std.testing.expectError(error.InvalidResponse, fixtureRun(scratch, .{ .number = 0 }));
    try std.testing.expectError(error.InvalidResponse, fixtureRun(scratch, .{ .conclusion_json = "null" }));
    try std.testing.expectError(error.InvalidResponse, fixtureRun(scratch, .{ .conclusion_json = "2" }));
    try std.testing.expectError(error.InvalidResponse, fixtureRun(scratch, .{ .status = "queued" }));
    try std.testing.expectError(error.InvalidResponse, fixtureRun(scratch, .{ .status = "future_status" }));
    try std.testing.expectError(error.InvalidResponse, fixtureRun(scratch, .{ .conclusion_json = "\"future_conclusion\"" }));
    try std.testing.expectError(error.InvalidResponse, fixtureRun(scratch, .{ .head_sha = "invalid" }));
    try std.testing.expectError(error.InvalidResponse, Timestamp.parse("2026-02-29T12:00:00Z"));
    try std.testing.expectEqual(null, try fixtureRun(scratch, .{ .event = "merge_group" }));
    try std.testing.expectEqual(null, try fixtureRun(scratch, .{ .event = "pull_request_target" }));
}

test "PRW-ACTIONS attribute only explicit or uniquely corroborated pull requests" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const watched: Pull = .{ .key = incident_pr, .source_repo = incident_fork, .source_ref = "source/topic", .head = try sha(incident_sha) };
    const run = (try fixtureRun(scratch, .{})).?;
    const link: RollupLink = .{ .pull = watched.key, .head = watched.head, .run = incident_run, .suite = incident_suite };
    const candidate: Candidate = .{
        .pull = watched.key,
        .source_repo = watched.source_repo,
        .source_ref = watched.source_ref,
        .created_at = try Timestamp.parse("2026-12-01T11:00:00Z"),
        .final_closed_at = try Timestamp.parse("2026-12-01T13:00:00Z"),
    };
    var competitor = candidate;
    competitor.pull.number += 1;
    var later = competitor;
    later.created_at = try Timestamp.parse("2026-12-02T11:00:00Z");
    later.final_closed_at = null;
    var earlier = competitor;
    earlier.final_closed_at = try Timestamp.parse("2026-12-01T11:59:59Z");
    var same_second = competitor;
    same_second.final_closed_at = run.created_at;
    var other_ref = competitor;
    other_ref.source_ref = "source/elsewhere";
    var other_fork = competitor;
    other_fork.source_repo = @fromBackingInt(@intCast(21));
    var wrong_suite = link;
    wrong_suite.suite = @fromBackingInt(@intCast(1));
    var wrong_run = link;
    wrong_run.run = @fromBackingInt(@intCast(1));
    var wrong_pull = link;
    wrong_pull.pull = competitor.pull;
    var wrong_head = link;
    wrong_head.head[0] ^= 1;
    for ([_]struct { evidence: Evidence, matches: bool }{
        .{ .evidence = .{}, .matches = false },
        .{ .evidence = .{ .rollup = &.{link} }, .matches = false },
        .{ .evidence = .{ .rollup = &.{link}, .candidates = .{ .complete = &.{} } }, .matches = false },
        .{ .evidence = .{ .rollup = &.{ wrong_suite, wrong_run, wrong_pull, wrong_head }, .candidates = .{ .complete = &.{candidate} } }, .matches = false },
        .{ .evidence = .{ .rollup = &.{link}, .candidates = .{ .complete = &.{competitor} } }, .matches = false },
        .{ .evidence = .{ .rollup = &.{link}, .candidates = .{ .complete = &.{ candidate, competitor } } }, .matches = false },
        .{ .evidence = .{ .rollup = &.{link}, .candidates = .{ .complete = &.{ candidate, same_second } } }, .matches = false },
        .{ .evidence = .{ .rollup = &.{link}, .candidates = .{ .complete = &.{ candidate, later, earlier, other_ref, other_fork } } }, .matches = true },
    }) |case| try std.testing.expectEqual(case.matches, run.attribute(watched, null, case.evidence) == .attributed);

    const evidence: Evidence = .{ .rollup = &.{link}, .candidates = .{ .complete = &.{candidate} } };
    const explicit_json = "{\"number\":2736,\"base\":{\"repo\":{\"id\":10}},\"head\":{\"repo\":{\"id\":20},\"ref\":\"source/topic\",\"sha\":\"" ++ incident_sha ++ "\"}}";
    const conflicting_json = "{\"number\":2737,\"base\":{\"repo\":{\"id\":10}},\"head\":{\"repo\":{\"id\":20},\"ref\":\"source/topic\",\"sha\":\"" ++ incident_sha ++ "\"}}";
    const explicit = (try fixtureRun(scratch, .{ .links_json = "[" ++ explicit_json ++ "]" })).?;
    try std.testing.expect(explicit.attribute(watched, null, .{}) == .attributed);
    const conflicting = (try fixtureRun(scratch, .{ .links_json = "[" ++ explicit_json ++ "," ++ conflicting_json ++ "]" })).?;
    try std.testing.expect(conflicting.attribute(watched, null, evidence) != .attributed);
    const rerun = (try fixtureRun(scratch, .{ .number = 2, .conclusion_json = "\"success\"" })).?;
    try std.testing.expect(rerun.attribute(watched, null, evidence) == .attributed);
    for ([_][]const u8{ "{\"id\":21}", "null" }) |repo| {
        const wrong_fork = (try fixtureRun(scratch, .{ .source_repo_json = repo })).?;
        try std.testing.expect(wrong_fork.attribute(watched, null, evidence) != .attributed);
    }
    const same_repo = (try fixtureRun(scratch, .{ .source_repo_json = "{\"id\":10}" })).?;
    var same_repo_pull = watched;
    same_repo_pull.source_repo = incident_base;
    var same_repo_candidate = candidate;
    same_repo_candidate.source_repo = incident_base;
    try std.testing.expect(same_repo.attribute(same_repo_pull, null, .{
        .rollup = &.{link},
        .candidates = .{ .complete = &.{same_repo_candidate} },
    }) == .attributed);
    const wrong_base = (try fixtureRun(scratch, .{ .base_repo_json = "{\"id\":11}" })).?;
    try std.testing.expect(wrong_base.attribute(watched, null, evidence) != .attributed);
    for ([_][]const u8{ "Source/topic", "refs/pull/2736/merge", "gh-readonly-queue/main/pr-2736" }) |ref| {
        const wrong_ref = (try fixtureRun(scratch, .{ .source_ref = ref })).?;
        try std.testing.expect(wrong_ref.attribute(watched, null, evidence) != .attributed);
        if (std.mem.eql(u8, ref, "Source/topic")) continue;
        var synthetic_pull = watched;
        synthetic_pull.source_ref = ref;
        var synthetic_candidate = candidate;
        synthetic_candidate.source_ref = ref;
        try std.testing.expect(wrong_ref.attribute(synthetic_pull, null, .{ .rollup = &.{link}, .candidates = .{ .complete = &.{synthetic_candidate} } }) != .attributed);
    }
}
