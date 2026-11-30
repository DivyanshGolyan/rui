const std = @import("std");

pub const PrKey = struct {
    owner: []const u8,
    repo: []const u8,
    number: u64,
};

pub fn parseUrl(url: []const u8) error{InvalidUrl}!PrKey {
    const prefix = "https://github.com/";
    if (!std.mem.startsWith(u8, url, prefix)) return error.InvalidUrl;
    var parts = std.mem.splitScalar(u8, url[prefix.len..], '/');
    const owner = parts.next() orelse return error.InvalidUrl;
    const repo = parts.next() orelse return error.InvalidUrl;
    const pull = parts.next() orelse return error.InvalidUrl;
    const number_text = parts.next() orelse return error.InvalidUrl;
    if (parts.next() != null or !std.mem.eql(u8, pull, "pull")) return error.InvalidUrl;
    if (!validOwner(owner) or !validRepo(repo) or number_text.len == 0 or number_text.len > 20) return error.InvalidUrl;
    for (number_text) |c| if (!std.ascii.isDigit(c)) return error.InvalidUrl;
    if (number_text[0] == '0') return error.InvalidUrl;
    const number = std.fmt.parseInt(u64, number_text, 10) catch return error.InvalidUrl;
    return .{ .owner = owner, .repo = repo, .number = number };
}

fn validOwner(s: []const u8) bool {
    if (s.len == 0 or s.len > 39 or !std.ascii.isAlphanumeric(s[0]) or !std.ascii.isAlphanumeric(s[s.len - 1])) return false;
    for (s, 0..) |c, i| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
        if (c == '-' and i > 0 and s[i - 1] == '-') return false;
    }
    return true;
}

fn validRepo(s: []const u8) bool {
    if (s.len == 0 or s.len > 100 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

pub const Digest = [20]u8;
pub const Identity = [32]u8;
pub const Lifecycle = enum { open, draft, closed, merged };
pub const Checks = enum { pending, passing, failing, incomplete };
pub const Reviews = enum { none, pending, approved, changes_requested, incomplete };
pub const Coverage = enum { complete, partial };
pub const CheckState = enum { pending, success, failure, neutral, skipped };
pub const CheckSource = enum { check_run, commit_status };
pub const observation_page_size = 100;
pub const observation_page_limit = 10;
const max_check_runs = observation_page_size * observation_page_limit;

pub const Check = struct {
    source: CheckSource,
    identity: Identity,
    updated_at: i64,
    id: u64,
    state: CheckState,
};

pub const ReviewDecision = enum { approved, changes_requested, dismissed, comment };
pub const Review = struct {
    reviewer: Identity,
    submitted_at: i64,
    id: u64,
    decision: ReviewDecision,
    applicable: bool,
};

pub const Observation = struct {
    observed_at: i64,
    head_before: Digest,
    head_after: Digest,
    lifecycle: Lifecycle,
    checks: []const Check,
    checks_coverage: Coverage,
    reviews: []const Review,
    reviews_coverage: Coverage,
    review_requested: bool,
};

pub const Snapshot = struct {
    observed_at: i64,
    head: Digest,
    lifecycle: Lifecycle,
    checks: Checks,
    reviews: Reviews,
};
pub const Changes = packed struct {
    head: bool = false,
    lifecycle: bool = false,
    checks: bool = false,
    reviews: bool = false,

    pub fn any(self: Changes) bool {
        return self.head or self.lifecycle or self.checks or self.reviews;
    }

    pub fn with(self: Changes, other: Changes) Changes {
        return .{ .head = self.head or other.head, .lifecycle = self.lifecycle or other.lifecycle, .checks = self.checks or other.checks, .reviews = self.reviews or other.reviews };
    }
};
pub const Reduction = struct {
    snapshot: Snapshot,
    changed: Changes,
    coverage: Coverage,
};

pub fn changesBetween(previous: ?Snapshot, current: Snapshot) Changes {
    const old = previous orelse return .{ .head = true, .lifecycle = true, .checks = true, .reviews = true };
    return .{
        .head = !std.mem.eql(u8, &old.head, &current.head),
        .lifecycle = old.lifecycle != current.lifecycle,
        .checks = old.checks != current.checks and old.checks != .incomplete and current.checks != .incomplete,
        .reviews = old.reviews != current.reviews and old.reviews != .incomplete and current.reviews != .incomplete,
    };
}

/// The baseline after a change was reported: the current values, keeping the old ones it could not read.
pub fn advance(baseline: Snapshot, current: Snapshot) Snapshot {
    var next = current;
    if (current.checks == .incomplete) next.checks = baseline.checks;
    if (current.reviews == .incomplete) next.reviews = baseline.reviews;
    return next;
}

pub fn rebase(baseline: Snapshot, current: Snapshot) Snapshot {
    var next = baseline;
    if (baseline.checks == .incomplete) next.checks = current.checks;
    if (baseline.reviews == .incomplete) next.reviews = current.reviews;
    return next;
}

pub fn reduce(previous: ?Snapshot, observation: Observation) error{HeadChanged}!Reduction {
    if (!std.mem.eql(u8, &observation.head_before, &observation.head_after)) return error.HeadChanged;
    const snapshot: Snapshot = .{
        .observed_at = observation.observed_at,
        .head = observation.head_before,
        .lifecycle = observation.lifecycle,
        .checks = reduceChecks(observation.checks, observation.checks_coverage),
        .reviews = reduceReviews(observation.reviews, observation.reviews_coverage, observation.review_requested),
    };
    const changed = changesBetween(previous, snapshot);
    return .{
        .snapshot = snapshot,
        .changed = changed,
        .coverage = if (observation.checks_coverage == .complete and observation.reviews_coverage == .complete) .complete else .partial,
    };
}

fn newer(time: i64, id: u64, other_time: i64, other_id: u64) bool {
    return time > other_time or (time == other_time and id > other_id);
}

fn reduceChecks(checks: []const Check, coverage: Coverage) Checks {
    if (coverage == .partial) return .incomplete;
    var any = false;
    var pending = false;
    for (checks, 0..) |check, i| {
        var superseded = false;
        for (checks, 0..) |other, j| {
            if (i == j or check.source != other.source or !std.mem.eql(u8, &check.identity, &other.identity)) continue;
            if (newer(other.updated_at, other.id, check.updated_at, check.id)) {
                superseded = true;
                break;
            }
        }
        if (superseded) continue;
        any = true;
        switch (check.state) {
            .failure => return .failing,
            .pending => pending = true,
            .success, .neutral, .skipped => {},
        }
    }
    if (!any or pending) return .pending;
    return .passing;
}

fn reduceReviews(reviews: []const Review, coverage: Coverage, requested: bool) Reviews {
    if (coverage == .partial) return .incomplete;
    var approved = false;
    for (reviews, 0..) |review, i| {
        if (!review.applicable or review.decision == .comment) continue;
        var superseded = false;
        for (reviews, 0..) |other, j| {
            if (i == j or !other.applicable or other.decision == .comment or !std.mem.eql(u8, &review.reviewer, &other.reviewer)) continue;
            if (newer(other.submitted_at, other.id, review.submitted_at, review.id)) {
                superseded = true;
                break;
            }
        }
        if (superseded) continue;
        switch (review.decision) {
            .changes_requested => return .changes_requested,
            .approved => approved = true,
            .dismissed, .comment => {},
        }
    }
    if (requested) return .pending;
    return if (approved) .approved else .none;
}

pub const Outcome = enum {
    changed,
    closed,
    merged,
    no_change,
    network_failure,
    rate_limited,
    revoked,
    pr_inaccessible,
    account_unavailable,
    gh_unavailable,
    account_discovery_failed,

    pub fn succeeds(self: Outcome) bool {
        return switch (self) {
            .changed, .closed, .merged, .no_change => true,
            else => false,
        };
    }

    fn carriesSnapshot(self: Outcome) bool {
        return switch (self) {
            .changed, .closed, .merged, .no_change, .network_failure, .rate_limited => true,
            .revoked, .pr_inaccessible, .account_unavailable, .gh_unavailable, .account_discovery_failed => false,
        };
    }
};

pub fn endingOutcome(baseline: Snapshot, current: Snapshot) ?Outcome {
    switch (current.lifecycle) {
        .closed => return .closed,
        .merged => return .merged,
        .open, .draft => {},
    }
    const changed = changesBetween(baseline, current);
    if (changed.head or changed.lifecycle or changed.reviews) return .changed;
    if (changed.checks and (current.checks == .passing or current.checks == .failing)) return .changed;
    return null;
}

pub const Latest = struct { snapshot: Snapshot, changed: Changes, coverage: Coverage };

pub const max_retry_seconds: i64 = 3600;
pub const max_failures = 5;

pub const Pacing = struct {
    poll_ms: u64 = 60_000,
    poll_jitter_ms: u64 = 5000,
    second_ms: u64 = 1000,
    budget_wait_ms: u64 = 40_000,

    pub const loopback: Pacing = .{ .poll_ms = 100, .poll_jitter_ms = 10, .second_ms = 10, .budget_wait_ms = 300 };
};

pub const Watch = struct {
    pacing: Pacing,
    seed: u64,
    baseline: ?Snapshot = null,
    latest: ?Latest = null,
    /// Changes a report could not deliver yet; the next report carries them.
    owed: Changes = .{},
    failures: u8 = 0,
    // One worker retains at most 8,000 bytes of pending Check Run IDs.
    pending_check_runs: [max_check_runs]u64 = undefined,
    pending_check_run_count: usize = 0,
    /// The head the pending Check Run IDs were seen on; a failure counts only on that same head.
    pending_head: ?Digest = null,

    pub const Fault = enum {
        revoked,
        inaccessible,
        budget_exhausted,
        rate_limited,
        transient,
    };

    /// What became of a reported change.
    pub const Report = enum {
        /// The owning Session was told; keep watching from this snapshot.
        delivered,
        /// Nobody was told because the call is still in the foreground; its caller hears it as the result.
        held,
        /// The Session's backlog is full; report it again with the next poll's changes.
        deferred,
    };

    pub const Event = union(enum) {
        expired,
        reported: Report,
        observed: struct { observation: Observation, seen_at: i64, remaining_ms: u64 },
        failed: struct { fault: Fault, retry_at: ?i64 = null, seen_at: i64, remaining_ms: u64 },
    };

    pub const End = struct { outcome: Outcome, latest: ?Latest = null, retry_at: ?i64 = null };
    pub const Decision = union(enum) { wait_ms: u64, report: Latest, end: End };

    pub fn init(self: *Watch, pacing: Pacing, seed: u64) void {
        self.pacing = pacing;
        self.seed = seed;
        self.baseline = null;
        self.latest = null;
        self.owed = .{};
        self.failures = 0;
        self.pending_check_run_count = 0;
        self.pending_head = null;
    }

    pub fn step(self: *Watch, event: Event) Decision {
        switch (event) {
            .expired => return self.ended(if (self.owed.any()) .changed else .no_change, null),
            .reported => |report| switch (report) {
                .held => return self.ended(.changed, null),
                .delivered => {
                    const latest = self.latest.?;
                    self.baseline = advance(self.baseline.?, latest.snapshot);
                    self.owed = .{};
                    return self.polled();
                },
                .deferred => {
                    self.owed = self.owed.with(self.latest.?.changed);
                    return self.polled();
                },
            },
            .observed => |event_observed| {
                const observed = reduce(null, event_observed.observation) catch return self.step(.{ .failed = .{
                    .fault = .transient,
                    .seen_at = event_observed.seen_at,
                    .remaining_ms = event_observed.remaining_ms,
                } });
                const first = self.baseline orelse observed.snapshot;
                var changed = changesBetween(first, observed.snapshot);
                const newly_failed = observed.snapshot.checks != .incomplete and
                    self.observeCheckRuns(observed.snapshot.head, event_observed.observation.checks);
                changed.checks = changed.checks or newly_failed;
                const owed = self.owed.any();
                changed = changed.with(self.owed);
                self.latest = .{ .snapshot = observed.snapshot, .changed = changed, .coverage = observed.coverage };
                self.baseline = rebase(first, observed.snapshot);
                self.failures = 0;
                const ending = endingOutcome(first, observed.snapshot);
                if (ending) |outcome| if (outcome != .changed) return self.ended(outcome, null);
                if (ending != null or newly_failed or owed) return .{ .report = self.latest.? };
                return self.polled();
            },
            .failed => |failed| switch (failed.fault) {
                .revoked => return self.ended(.revoked, null),
                .inaccessible => return self.ended(.pr_inaccessible, null),
                .budget_exhausted => return .{ .wait_ms = self.pacing.budget_wait_ms + self.jitter(self.pacing.budget_wait_ms) },
                .rate_limited, .transient => {
                    self.failures +|= 1;
                    const limited = failed.fault == .rate_limited;
                    const hold_ms = self.backoffMs(failed.retry_at, failed.seen_at);
                    if (limited and failed.retry_at != null and hold_ms >= failed.remaining_ms) return self.ended(.rate_limited, failed.retry_at);
                    if (self.failures >= max_failures) return self.ended(if (limited) .rate_limited else .network_failure, failed.retry_at);
                    return .{ .wait_ms = hold_ms };
                },
            },
        }
    }

    /// Reseeds the pending Check Run IDs from a complete observation of `head`, and says whether one that was
    /// pending on that same head has since failed. A new head is seeded, never compared across heads.
    fn observeCheckRuns(self: *Watch, head: Digest, checks: []const Check) bool {
        // Complete observations are bounded by the shared page limits.
        var run_count: usize = 0;
        for (checks) |check| {
            if (check.source == .check_run) run_count += 1;
        }
        std.debug.assert(run_count <= max_check_runs);

        const same_head = if (self.pending_head) |seen_head| std.mem.eql(u8, &seen_head, &head) else false;
        const previous = if (same_head) self.pending_check_runs[0..self.pending_check_run_count] else &.{};
        var failed = false;
        for (checks) |check| {
            if (check.source == .check_run and check.state == .failure and
                std.mem.indexOfScalar(u64, previous, check.id) != null) failed = true;
        }
        // Always replace the pending set, so a failure is reported once, not again on every later poll.
        self.pending_head = head;
        self.pending_check_run_count = 0;
        for (checks) |check| {
            if (check.source == .check_run and check.state == .pending) {
                self.pending_check_runs[self.pending_check_run_count] = check.id;
                self.pending_check_run_count += 1;
            }
        }
        return failed;
    }

    fn polled(self: *const Watch) Decision {
        return .{ .wait_ms = self.pacing.poll_ms + self.jitter(self.pacing.poll_jitter_ms) };
    }

    fn ended(self: *const Watch, outcome: Outcome, retry_at: ?i64) Decision {
        return .{ .end = .{ .outcome = outcome, .latest = self.latest, .retry_at = retry_at } };
    }

    fn jitter(self: *const Watch, modulus: u64) u64 {
        return if (modulus == 0) 0 else self.seed % modulus;
    }

    fn backoffMs(self: *const Watch, retry_at: ?i64, seen_at: i64) u64 {
        const seconds: u64 = if (retry_at) |when|
            @intCast(@max(1, @min(max_retry_seconds, when - seen_at)))
        else
            @as(u64, 1) << @intCast(@min(self.failures, 6));
        return seconds * self.pacing.second_ms + self.jitter(self.pacing.second_ms);
    }
};

pub const max_resolution_bytes = 8192;

pub fn encodeOutcome(buffer: []u8, outcome: Outcome, latest: ?Latest, retry_at: ?i64) error{NoSpaceLeft}![]const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    out.print("{{\"outcome\":\"{s}\"", .{@tagName(outcome)}) catch return error.NoSpaceLeft;
    if (outcome.carriesSnapshot()) {
        if (latest) |value| {
            const snapshot = value.snapshot;
            out.print(",\"snapshot\":{{\"observed_at\":{d},\"head_sha\":\"{x}\",\"lifecycle\":\"{s}\",\"checks\":\"{s}\",\"reviews\":\"{s}\"}},\"changed\":[", .{
                snapshot.observed_at,
                &snapshot.head,
                @tagName(snapshot.lifecycle),
                @tagName(snapshot.checks),
                @tagName(snapshot.reviews),
            }) catch return error.NoSpaceLeft;
            var first = true;
            for ([_]struct { name: []const u8, changed: bool }{
                .{ .name = "head", .changed = value.changed.head },
                .{ .name = "lifecycle", .changed = value.changed.lifecycle },
                .{ .name = "checks", .changed = value.changed.checks },
                .{ .name = "reviews", .changed = value.changed.reviews },
            }) |dimension| {
                if (!dimension.changed) continue;
                out.print("{s}\"{s}\"", .{ if (first) "" else ",", dimension.name }) catch return error.NoSpaceLeft;
                first = false;
            }
            out.print("],\"coverage\":\"{s}\"", .{@tagName(value.coverage)}) catch return error.NoSpaceLeft;
        } else out.writeAll(",\"snapshot\":null") catch return error.NoSpaceLeft;
    }
    if (outcome == .rate_limited) {
        if (retry_at) |when| out.print(",\"retry_at\":{d}", .{when}) catch return error.NoSpaceLeft else out.writeAll(",\"retry_at\":null") catch return error.NoSpaceLeft;
    }
    out.writeAll("}") catch return error.NoSpaceLeft;
    return out.buffered();
}

pub fn encodeAccountChoice(buffer: []u8, names: []const []const u8) error{NoSpaceLeft}![]const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    if (names.len == 0) {
        out.writeAll("{\"outcome\":\"auth_required\",\"host\":\"github.com\"}") catch return error.NoSpaceLeft;
        return out.buffered();
    }
    out.writeAll("{\"outcome\":\"account_required\",\"host\":\"github.com\",\"usernames\":[") catch return error.NoSpaceLeft;
    for (names, 0..) |name, i| out.print("{s}\"{s}\"", .{ if (i == 0) "" else ",", name }) catch return error.NoSpaceLeft;
    out.writeAll("]}") catch return error.NoSpaceLeft;
    return out.buffered();
}

test "PRW-1 URL accepts only bounded unambiguous GitHub pull requests" {
    _ = try parseUrl("https://github.com/alice_acme/repo/pull/1");
    try std.testing.expectError(error.InvalidUrl, parseUrl("https://github.com/_alice/repo/pull/1"));
    const key = try parseUrl("https://github.com/Octocat/a-repo_1.git/pull/42");
    try std.testing.expectEqualStrings("Octocat", key.owner);
    try std.testing.expectEqualStrings("a-repo_1.git", key.repo);
    try std.testing.expectEqual(@as(u64, 42), key.number);
    const bad = [_][]const u8{
        "http://github.com/a/b/pull/1",                     "https://GITHUB.com/a/b/pull/1",
        "https://github.com.evil/a/b/pull/1",               "https://x@github.com/a/b/pull/1",
        "https://github.com:443/a/b/pull/1",                "https://github.com/a/b/pull/0",
        "https://github.com/a/b/pull/01",                   "https://github.com/a/b/pull/1/",
        "https://github.com/a/b/pull/1?q=x",                "https://github.com/a/b/pull/1#x",
        "https://github.com/a/%62/pull/1",                  "https://github.com/a/../pull/1",
        "https://github.com/a/b/pull/18446744073709551616", "https://github.com/a--b/b/pull/1",
        "https://github.com/a/b/issues/1",                  "https://github.com/a/b/pull/+1",
    };
    for (bad) |url| try std.testing.expectError(error.InvalidUrl, parseUrl(url));
}

test "PRW-2 typed observations reject head races and report only semantic changes" {
    const a: Digest = @splat(1);
    const b: Digest = @splat(2);
    var obs: Observation = .{ .observed_at = 1, .head_before = a, .head_after = a, .lifecycle = .open, .checks = &.{}, .checks_coverage = .complete, .reviews = &.{}, .reviews_coverage = .complete, .review_requested = false };
    const first = try reduce(null, obs);
    try std.testing.expectEqual(Checks.pending, first.snapshot.checks);
    try std.testing.expectEqual(Reviews.none, first.snapshot.reviews);
    try std.testing.expectEqual(Changes{ .head = true, .lifecycle = true, .checks = true, .reviews = true }, first.changed);
    obs.observed_at = 2;
    const same = try reduce(first.snapshot, obs);
    try std.testing.expectEqual(Changes{}, same.changed);
    obs.head_after = b;
    try std.testing.expectError(error.HeadChanged, reduce(first.snapshot, obs));
    obs.head_before = b;
    obs.lifecycle = .merged;
    const changed = try reduce(first.snapshot, obs);
    try std.testing.expect(changed.changed.head and changed.changed.lifecycle);
    try std.testing.expectEqual(Checks.pending, changed.snapshot.checks);
    const old_approval = [_]Review{.{ .reviewer = @splat(1), .submitted_at = 1, .id = 1, .decision = .approved, .applicable = true }};
    obs.head_before = a;
    obs.head_after = a;
    obs.reviews = &old_approval;
    const approved = try reduce(null, obs);
    try std.testing.expectEqual(Reviews.approved, approved.snapshot.reviews);
    var stale_approval = old_approval;
    stale_approval[0].applicable = false;
    obs.head_before = b;
    obs.head_after = b;
    obs.reviews = &stale_approval;
    const reset = try reduce(approved.snapshot, obs);
    try std.testing.expectEqual(Reviews.none, reset.snapshot.reviews);
    try std.testing.expect(reset.changed.head and reset.changed.reviews);
    obs.checks_coverage = .partial;
    obs.reviews_coverage = .partial;
    const partial = try reduce(changed.snapshot, obs);
    try std.testing.expectEqual(Coverage.partial, partial.coverage);
    try std.testing.expectEqual(Checks.incomplete, partial.snapshot.checks);
    try std.testing.expectEqual(Reviews.incomplete, partial.snapshot.reviews);
}

test "PRW-3 latest check runs and status contexts determine aggregate checks" {
    const one: Identity = @splat(1);
    const checks = [_]Check{
        .{ .source = .check_run, .identity = one, .updated_at = 1, .id = 1, .state = .failure },
        .{ .source = .check_run, .identity = one, .updated_at = 2, .id = 2, .state = .success },
        .{ .source = .commit_status, .identity = one, .updated_at = 1, .id = 3, .state = .pending },
    };
    try std.testing.expectEqual(Checks.pending, testChecks(&checks, .complete));
    try std.testing.expectEqual(Checks.passing, testChecks(checks[0..2], .complete));
    try std.testing.expectEqual(Checks.failing, testChecks(checks[0..1], .complete));
    try std.testing.expectEqual(Checks.incomplete, testChecks(&checks, .partial));
    for ([_]CheckState{ .success, .neutral, .skipped }) |state| {
        const item = [_]Check{.{ .source = .check_run, .identity = one, .updated_at = 1, .id = 1, .state = state }};
        try std.testing.expectEqual(Checks.passing, testChecks(&item, .complete));
    }
}

test "PRW-4 latest applicable reviewer decisions determine observed reviews" {
    const one: Identity = @splat(1);
    const two: Identity = @splat(2);
    var reviews = [_]Review{
        .{ .reviewer = one, .submitted_at = 1, .id = 1, .decision = .changes_requested, .applicable = true },
        .{ .reviewer = one, .submitted_at = 2, .id = 2, .decision = .approved, .applicable = true },
        .{ .reviewer = one, .submitted_at = 3, .id = 3, .decision = .comment, .applicable = true },
        .{ .reviewer = two, .submitted_at = 1, .id = 4, .decision = .changes_requested, .applicable = true },
    };
    try std.testing.expectEqual(Reviews.approved, testReviews(reviews[0..3], .complete, false));
    try std.testing.expectEqual(Reviews.changes_requested, testReviews(&reviews, .complete, false));
    reviews[3].applicable = false;
    try std.testing.expectEqual(Reviews.pending, testReviews(&reviews, .complete, true));
    reviews[1].decision = .dismissed;
    try std.testing.expectEqual(Reviews.none, testReviews(&reviews, .complete, false));
    try std.testing.expectEqual(Reviews.incomplete, testReviews(&reviews, .partial, false));
    const force_push_back = [_]Review{
        .{ .reviewer = one, .submitted_at = 1, .id = 1, .decision = .approved, .applicable = true },
        .{ .reviewer = one, .submitted_at = 2, .id = 2, .decision = .changes_requested, .applicable = false },
    };
    try std.testing.expectEqual(Reviews.approved, testReviews(&force_push_back, .complete, false));
    var dismissed = force_push_back;
    dismissed[1].decision = .dismissed;
    try std.testing.expectEqual(Reviews.approved, testReviews(&dismissed, .complete, false));
    dismissed[1].applicable = true;
    try std.testing.expectEqual(Reviews.none, testReviews(&dismissed, .complete, false));
}

fn testChecks(checks: []const Check, coverage: Coverage) Checks {
    const head: Digest = @splat(0);
    const result = reduce(null, .{ .observed_at = 0, .head_before = head, .head_after = head, .lifecycle = .open, .checks = checks, .checks_coverage = coverage, .reviews = &.{}, .reviews_coverage = .complete, .review_requested = false }) catch unreachable;
    return result.snapshot.checks;
}

fn testReviews(reviews: []const Review, coverage: Coverage, requested: bool) Reviews {
    const head: Digest = @splat(0);
    const result = reduce(null, .{ .observed_at = 0, .head_before = head, .head_after = head, .lifecycle = .open, .checks = &.{}, .checks_coverage = .complete, .reviews = reviews, .reviews_coverage = coverage, .review_requested = requested }) catch unreachable;
    return result.snapshot.reviews;
}

fn testSnapshot(lifecycle: Lifecycle, checks: Checks, reviews: Reviews) Snapshot {
    return .{ .observed_at = 7, .head = @splat(0xab), .lifecycle = lifecycle, .checks = checks, .reviews = reviews };
}

test "PRW-61 a watch ends on a new head, lifecycle, reviews, settled checks or a closed pull request" {
    const base = testSnapshot(.open, .pending, .none);
    try std.testing.expectEqual(@as(?Outcome, null), endingOutcome(base, base));
    try std.testing.expectEqual(@as(?Outcome, null), endingOutcome(base, testSnapshot(.open, .incomplete, .none)));
    try std.testing.expectEqual(@as(?Outcome, null), endingOutcome(testSnapshot(.open, .passing, .none), testSnapshot(.open, .pending, .none)));
    try std.testing.expectEqual(@as(?Outcome, null), endingOutcome(testSnapshot(.open, .passing, .none), testSnapshot(.open, .incomplete, .none)));
    try std.testing.expectEqual(@as(?Outcome, null), endingOutcome(testSnapshot(.open, .incomplete, .none), testSnapshot(.open, .passing, .none)));
    try std.testing.expectEqual(@as(?Outcome, null), endingOutcome(base, testSnapshot(.open, .pending, .incomplete)));
    for ([_]Checks{ .passing, .failing }) |settled| {
        try std.testing.expectEqual(@as(?Outcome, .changed), endingOutcome(base, testSnapshot(.open, settled, .none)));
    }
    try std.testing.expectEqual(@as(?Outcome, .changed), endingOutcome(testSnapshot(.open, .passing, .none), testSnapshot(.open, .failing, .none)));
    for ([_]Reviews{ .pending, .approved, .changes_requested }) |reviews| {
        try std.testing.expectEqual(@as(?Outcome, .changed), endingOutcome(base, testSnapshot(.open, .pending, reviews)));
    }
    try std.testing.expectEqual(@as(?Outcome, .changed), endingOutcome(base, testSnapshot(.draft, .pending, .none)));
    var moved = base;
    moved.head = @splat(0xcd);
    try std.testing.expectEqual(@as(?Outcome, .changed), endingOutcome(base, moved));
    try std.testing.expectEqual(@as(?Outcome, .closed), endingOutcome(base, testSnapshot(.closed, .pending, .none)));
    try std.testing.expectEqual(@as(?Outcome, .merged), endingOutcome(base, testSnapshot(.merged, .pending, .none)));
    const closed = testSnapshot(.closed, .passing, .approved);
    try std.testing.expectEqual(@as(?Outcome, .closed), endingOutcome(closed, closed));
}

fn changedIf(ends: bool) ?Outcome {
    return if (ends) Outcome.changed else null;
}

const all_checks = [_]Checks{ .pending, .passing, .failing, .incomplete };
const all_reviews = [_]Reviews{ .none, .pending, .approved, .changes_requested, .incomplete };

test "PRW-73 checks and reviews change only between two complete values" {
    for (all_checks) |before| for (all_checks) |after| {
        const complete = before != .incomplete and after != .incomplete;
        const old = testSnapshot(.open, before, .none);
        const new = testSnapshot(.open, after, .none);
        try std.testing.expectEqual(complete and before != after, changesBetween(old, new).checks);
        const ends = complete and before != after and (after == .passing or after == .failing);
        try std.testing.expectEqual(changedIf(ends), endingOutcome(old, new));
    };
    for (all_reviews) |before| for (all_reviews) |after| {
        const complete = before != .incomplete and after != .incomplete;
        const old = testSnapshot(.open, .pending, before);
        const new = testSnapshot(.open, .pending, after);
        try std.testing.expectEqual(complete and before != after, changesBetween(old, new).reviews);
        try std.testing.expectEqual(changedIf(complete and before != after), endingOutcome(old, new));
    };
    try std.testing.expectEqual(Changes{ .head = true, .lifecycle = true, .checks = true, .reviews = true }, changesBetween(null, testSnapshot(.open, .incomplete, .incomplete)));
    var moved = testSnapshot(.open, .incomplete, .incomplete);
    moved.head = @splat(0xcd);
    try std.testing.expectEqual(@as(?Outcome, .changed), endingOutcome(testSnapshot(.open, .incomplete, .incomplete), moved));
    try std.testing.expectEqual(@as(?Outcome, .merged), endingOutcome(testSnapshot(.open, .passing, .none), testSnapshot(.merged, .incomplete, .incomplete)));
}

test "PRW-74 a baseline completes only the dimensions it could not read" {
    for (all_checks) |before| for (all_checks) |after| {
        const next = rebase(testSnapshot(.open, before, .approved), testSnapshot(.open, after, .none));
        try std.testing.expectEqual(if (before == .incomplete) after else before, next.checks);
        try std.testing.expectEqual(Reviews.approved, next.reviews);
    };
    for (all_reviews) |before| for (all_reviews) |after| {
        const next = rebase(testSnapshot(.open, .pending, before), testSnapshot(.open, .passing, after));
        try std.testing.expectEqual(if (before == .incomplete) after else before, next.reviews);
        try std.testing.expectEqual(Checks.pending, next.checks);
    };
    var current = testSnapshot(.draft, .passing, .approved);
    current.head = @splat(0xcd);
    current.observed_at = 99;
    const next = rebase(testSnapshot(.open, .incomplete, .incomplete), current);
    try std.testing.expectEqual(Lifecycle.open, next.lifecycle);
    try std.testing.expectEqual(@as(i64, 7), next.observed_at);
    try std.testing.expectEqualSlices(u8, &testSnapshot(.open, .pending, .none).head, &next.head);
}

fn seen(snapshot: Snapshot, coverage: Coverage) Watch.Event {
    const Fixture = struct {
        const pending = [_]Check{checkRun(1, .pending)};
        const passing = [_]Check{checkRun(1, .success)};
        const failing = [_]Check{checkRun(1, .failure)};
    };
    const checks: []const Check = switch (snapshot.checks) {
        .pending => &Fixture.pending,
        .passing => &Fixture.passing,
        .failing => &Fixture.failing,
        .incomplete => &.{},
    };
    std.debug.assert(snapshot.reviews == .none or snapshot.reviews == .incomplete);
    std.debug.assert((coverage == .partial) == (snapshot.checks == .incomplete or snapshot.reviews == .incomplete));
    return .{ .observed = .{
        .seen_at = snapshot.observed_at,
        .remaining_ms = 3_600_000,
        .observation = .{
            .observed_at = snapshot.observed_at,
            .head_before = snapshot.head,
            .head_after = snapshot.head,
            .lifecycle = snapshot.lifecycle,
            .checks = checks,
            .checks_coverage = if (snapshot.checks == .incomplete) .partial else .complete,
            .reviews = &.{},
            .reviews_coverage = if (snapshot.reviews == .incomplete) .partial else .complete,
            .review_requested = false,
        },
    } };
}

fn failedPoll(fault: Watch.Fault, retry_at: ?i64, remaining_ms: u64) Watch.Event {
    return .{ .failed = .{ .fault = fault, .retry_at = retry_at, .seen_at = 1000, .remaining_ms = remaining_ms } };
}

fn expectWait(expected_ms: u64, decision: Watch.Decision) !void {
    try std.testing.expectEqual(Watch.Decision{ .wait_ms = expected_ms }, decision);
}

fn expectReport(decision: Watch.Decision) !Latest {
    try std.testing.expect(decision == .report);
    return decision.report;
}

fn expectEnd(outcome: Outcome, retry_at: ?i64, decision: Watch.Decision) !void {
    try std.testing.expect(decision == .end);
    try std.testing.expectEqual(outcome, decision.end.outcome);
    try std.testing.expectEqual(retry_at, decision.end.retry_at);
}

test "PRW-75 a watch polls until a real change, and a partial page neither reports nor blinds it" {
    var state: Watch = .{ .pacing = .{ .poll_ms = 1000, .poll_jitter_ms = 100 }, .seed = 7 };
    try expectWait(1007, state.step(seen(testSnapshot(.open, .pending, .none), .complete)));
    try expectWait(1007, state.step(seen(testSnapshot(.open, .pending, .none), .complete)));
    try expectWait(1007, state.step(seen(testSnapshot(.open, .pending, .incomplete), .partial)));
    try std.testing.expectEqual(Coverage.partial, state.latest.?.coverage);
    try std.testing.expectEqual(Changes{}, state.latest.?.changed);
    try expectWait(1007, state.step(seen(testSnapshot(.open, .pending, .none), .complete)));
    try std.testing.expectEqual(Reviews.none, state.baseline.?.reviews);
    var moved = testSnapshot(.open, .pending, .none);
    moved.head = @splat(0xcd);
    const ended = state.step(seen(moved, .complete));
    const reported = try expectReport(ended);
    try std.testing.expectEqual(Changes{ .head = true }, reported.changed);
    try std.testing.expectEqualSlices(u8, &moved.head, &reported.snapshot.head);

    var partial_first: Watch = .{ .pacing = .{}, .seed = 0 };
    _ = partial_first.step(seen(testSnapshot(.open, .incomplete, .none), .partial));
    const passing = @call(.never_inline, seen, .{ testSnapshot(.open, .passing, .none), .complete });
    const later = @call(.never_inline, seen, .{ testSnapshot(.open, .pending, .none), .complete });
    try std.testing.expectEqual(CheckState.pending, later.observed.observation.checks[0].state);
    try std.testing.expect(partial_first.step(passing) == .wait_ms);
    try std.testing.expectEqual(Checks.passing, partial_first.baseline.?.checks);
    _ = try expectReport(partial_first.step(seen(testSnapshot(.open, .failing, .none), .complete)));

    var closed: Watch = .{ .pacing = .{}, .seed = 0 };
    try expectEnd(.closed, null, closed.step(seen(testSnapshot(.closed, .pending, .none), .complete)));
    var merged: Watch = .{ .pacing = .{}, .seed = 0 };
    try expectEnd(.merged, null, merged.step(seen(testSnapshot(.merged, .pending, .none), .complete)));
}

test "PRW-76 failures back off, recover, and end the watch only when they cannot be waited out" {
    const pacing: Pacing = .{ .second_ms = 1000, .budget_wait_ms = 400 };
    var failing: Watch = .{ .pacing = pacing, .seed = 0 };
    _ = failing.step(seen(testSnapshot(.open, .pending, .none), .complete));
    for ([_]u64{ 2000, 4000, 8000, 16_000 }) |hold| try expectWait(hold, failing.step(failedPoll(.transient, null, 3_600_000)));
    const network = failing.step(failedPoll(.transient, null, 3_600_000));
    try expectEnd(.network_failure, null, network);
    try std.testing.expect(network.end.latest != null);

    var recovering: Watch = .{ .pacing = pacing, .seed = 0 };
    for (0..4) |_| try std.testing.expect(recovering.step(failedPoll(.transient, null, 3_600_000)) == .wait_ms);
    _ = recovering.step(seen(testSnapshot(.open, .pending, .none), .complete));
    for (0..4) |_| try std.testing.expect(recovering.step(failedPoll(.transient, null, 3_600_000)) == .wait_ms);
    try expectEnd(.network_failure, null, recovering.step(failedPoll(.transient, null, 3_600_000)));

    var limited: Watch = .{ .pacing = pacing, .seed = 0 };
    try expectEnd(.rate_limited, 1030, limited.step(failedPoll(.rate_limited, 1030, 20_000)));
    var waits: Watch = .{ .pacing = pacing, .seed = 0 };
    try expectWait(30_000, waits.step(failedPoll(.rate_limited, 1030, 60_000)));
    try std.testing.expect(waits.step(failedPoll(.rate_limited, 1030, 30_000)) == .end);
    var unnamed: Watch = .{ .pacing = pacing, .seed = 0 };
    for (0..4) |_| try std.testing.expect(unnamed.step(failedPoll(.rate_limited, null, 3_600_000)) == .wait_ms);
    try expectEnd(.rate_limited, null, unnamed.step(failedPoll(.rate_limited, null, 3_600_000)));
    var mixed: Watch = .{ .pacing = pacing, .seed = 0 };
    for (0..4) |_| _ = mixed.step(failedPoll(.transient, null, 3_600_000));
    try expectEnd(.rate_limited, null, mixed.step(failedPoll(.rate_limited, null, 3_600_000)));
    var past: Watch = .{ .pacing = pacing, .seed = 0 };
    try expectWait(1000, past.step(failedPoll(.rate_limited, 900, 3_600_000)));
}

test "PRW-77 pacing, revocation, inaccessibility and the deadline" {
    const pacing: Pacing = .{ .second_ms = 1000, .budget_wait_ms = 400 };
    var paced: Watch = .{ .pacing = pacing, .seed = 5 };
    for (0..4) |_| _ = paced.step(failedPoll(.transient, null, 3_600_000));
    for (0..10) |_| try expectWait(405, paced.step(failedPoll(.budget_exhausted, null, 3_600_000)));
    try expectEnd(.network_failure, null, paced.step(failedPoll(.transient, null, 3_600_000)));

    var revoked: Watch = .{ .pacing = pacing, .seed = 0 };
    try expectEnd(.revoked, null, revoked.step(failedPoll(.revoked, null, 3_600_000)));
    var inaccessible: Watch = .{ .pacing = pacing, .seed = 0 };
    try expectEnd(.pr_inaccessible, null, inaccessible.step(failedPoll(.inaccessible, null, 3_600_000)));

    var never: Watch = .{ .pacing = pacing, .seed = 0 };
    const empty = never.step(.expired);
    try expectEnd(.no_change, null, empty);
    try std.testing.expect(empty.end.latest == null);
    var observed: Watch = .{ .pacing = pacing, .seed = 0 };
    _ = observed.step(seen(testSnapshot(.open, .pending, .none), .complete));
    const late = observed.step(.expired);
    try expectEnd(.no_change, null, late);
    try std.testing.expect(late.end.latest != null);

    for (std.enums.values(Outcome)) |outcome| {
        const delivered = outcome == .changed or outcome == .closed or outcome == .merged or outcome == .no_change;
        try std.testing.expectEqual(delivered, outcome.succeeds());
    }
}

test "PRW-82 a reported change keeps the watch going once delivered, ends it while held, and rides the next poll while deferred" {
    const base = testSnapshot(.open, .pending, .none);
    const settled = testSnapshot(.open, .passing, .none);
    var moved = settled;
    moved.head = @splat(0xcd);
    for (std.enums.values(Watch.Report)) |report| {
        var state: Watch = .{ .pacing = .{ .poll_ms = 1000, .poll_jitter_ms = 0 }, .seed = 0 };
        try expectWait(1000, state.step(seen(base, .complete)));
        try std.testing.expectEqual(Changes{ .checks = true }, (try expectReport(state.step(seen(settled, .complete)))).changed);
        const after = state.step(.{ .reported = report });
        switch (report) {
            .held => {
                try expectEnd(.changed, null, after);
                try std.testing.expectEqual(Changes{ .checks = true }, after.end.latest.?.changed);
                continue;
            },
            .delivered => {
                try expectWait(1000, after);
                try expectWait(1000, state.step(seen(settled, .complete)));
                try std.testing.expectEqual(Changes{ .head = true }, (try expectReport(state.step(seen(moved, .complete)))).changed);
            },
            .deferred => {
                try expectWait(1000, after);
                try std.testing.expectEqual(Changes{ .checks = true }, (try expectReport(state.step(seen(settled, .complete)))).changed);
                try expectWait(1000, state.step(.{ .reported = .deferred }));
                try std.testing.expectEqual(Changes{ .head = true, .checks = true }, (try expectReport(state.step(seen(moved, .complete)))).changed);
                try expectWait(1000, state.step(.{ .reported = .deferred }));
                try expectEnd(.changed, null, state.step(.expired));
                continue;
            },
        }
        try expectWait(1000, state.step(.{ .reported = .delivered }));
        try expectEnd(.no_change, null, state.step(.expired));
        var merged = moved;
        merged.lifecycle = .merged;
        try expectEnd(.merged, null, state.step(seen(merged, .complete)));
    }
}

test "PRW-62 a Resolution holds only typed values" {
    var buffer: [max_resolution_bytes]u8 = undefined;
    const latest: Latest = .{ .snapshot = testSnapshot(.open, .passing, .approved), .changed = .{ .head = true, .checks = true }, .coverage = .partial };
    try std.testing.expectEqualStrings(
        "{\"outcome\":\"changed\",\"snapshot\":{\"observed_at\":7,\"head_sha\":\"abababababababababababababababababababab\",\"lifecycle\":\"open\",\"checks\":\"passing\",\"reviews\":\"approved\"},\"changed\":[\"head\",\"checks\"],\"coverage\":\"partial\"}",
        try encodeOutcome(&buffer, .changed, latest, null),
    );
    try std.testing.expectEqualStrings(
        "{\"outcome\":\"no_change\",\"snapshot\":{\"observed_at\":7,\"head_sha\":\"abababababababababababababababababababab\",\"lifecycle\":\"open\",\"checks\":\"pending\",\"reviews\":\"none\"},\"changed\":[],\"coverage\":\"complete\"}",
        try encodeOutcome(&buffer, .no_change, .{ .snapshot = testSnapshot(.open, .pending, .none), .changed = .{}, .coverage = .complete }, 99),
    );
    try std.testing.expectEqualStrings("{\"outcome\":\"no_change\",\"snapshot\":null}", try encodeOutcome(&buffer, .no_change, null, null));
    try std.testing.expectEqualStrings("{\"outcome\":\"rate_limited\",\"snapshot\":null,\"retry_at\":1234}", try encodeOutcome(&buffer, .rate_limited, null, 1234));
    try std.testing.expectEqualStrings("{\"outcome\":\"rate_limited\",\"snapshot\":null,\"retry_at\":null}", try encodeOutcome(&buffer, .rate_limited, null, null));
    try std.testing.expectEqualStrings("{\"outcome\":\"network_failure\",\"snapshot\":null}", try encodeOutcome(&buffer, .network_failure, null, 5));
    for ([_]Outcome{ .revoked, .pr_inaccessible, .account_unavailable, .gh_unavailable, .account_discovery_failed }) |refusal| {
        const text = try encodeOutcome(&buffer, refusal, latest, 5);
        var expected: [64]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "{{\"outcome\":\"{s}\"}}", .{@tagName(refusal)}), text);
    }
    try std.testing.expectError(error.NoSpaceLeft, encodeOutcome(buffer[0..20], .changed, latest, null));
}

test "PRW-63 an account choice lists the sorted logins or asks for authentication" {
    var buffer: [max_resolution_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("{\"outcome\":\"auth_required\",\"host\":\"github.com\"}", try encodeAccountChoice(&buffer, &.{}));
    try std.testing.expectEqualStrings("{\"outcome\":\"account_required\",\"host\":\"github.com\",\"usernames\":[\"alice\",\"bob_2\"]}", try encodeAccountChoice(&buffer, &.{ "alice", "bob_2" }));
}

fn checkRun(id: u64, state: CheckState) Check {
    return .{ .source = .check_run, .identity = @splat(@truncate(id)), .updated_at = @intCast(id), .id = id, .state = state };
}

fn observeChecks(state: *Watch, head: Digest, lifecycle: Lifecycle, coverage: Coverage, checks: []const Check) !Watch.Decision {
    var event = seen(testSnapshot(lifecycle, .pending, .none), .complete);
    event.observed.observation = .{
        .observed_at = 7,
        .head_before = head,
        .head_after = head,
        .lifecycle = lifecycle,
        .checks = checks,
        .checks_coverage = coverage,
        .reviews = &.{},
        .reviews_coverage = .complete,
        .review_requested = false,
    };
    return state.step(event);
}

test "a pending Check Run failing reports a change on a same-head watch whose checks were already failing" {
    const head: Digest = @splat(0xab);
    const historical = checkRun(1, .failure);
    const pending = checkRun(2, .pending);
    const failed = checkRun(2, .failure);
    var state: Watch = .{ .pacing = .{}, .seed = 0 };
    for (0..2) |_| {
        try std.testing.expect((try observeChecks(&state, head, .open, .complete, &.{ historical, pending })) == .wait_ms);
    }
    try std.testing.expect((try observeChecks(&state, head, .open, .partial, &.{ historical, failed })) == .wait_ms);
    const ended = try observeChecks(&state, head, .open, .complete, &.{ historical, failed });
    const reported = try expectReport(ended);
    var buffer: [max_resolution_bytes]u8 = undefined;
    const text = try encodeOutcome(&buffer, .changed, reported, null);
    try std.testing.expectEqualStrings(
        "{\"outcome\":\"changed\",\"snapshot\":{\"observed_at\":7,\"head_sha\":\"abababababababababababababababababababab\",\"lifecycle\":\"open\",\"checks\":\"failing\",\"reviews\":\"none\"},\"changed\":[\"checks\"],\"coverage\":\"complete\"}",
        text,
    );
}

test "only a previously pending Check Run ID counts as a new failure, and each failure is reported once" {
    const head: Digest = @splat(0xab);
    const historical = checkRun(1, .failure);
    const pending = checkRun(2, .pending);
    const failed = checkRun(2, .failure);
    const rerun_pending = checkRun(3, .pending);
    const rerun_failed = checkRun(3, .failure);
    var state: Watch = .{ .pacing = .{}, .seed = 0 };
    try std.testing.expect((try observeChecks(&state, head, .open, .complete, &.{ historical, pending })) == .wait_ms);
    try std.testing.expect((try observeChecks(&state, head, .open, .complete, &.{ historical, rerun_failed })) == .wait_ms);
    try std.testing.expect((try observeChecks(&state, head, .open, .complete, &.{ historical, failed, rerun_failed })) == .wait_ms);
    try std.testing.expect((try observeChecks(&state, head, .open, .partial, &.{ historical, rerun_pending })) == .wait_ms);
    try std.testing.expect((try observeChecks(&state, head, .open, .complete, &.{ historical, rerun_failed })) == .wait_ms);
    const next_run = checkRun(4, .pending);
    try std.testing.expect((try observeChecks(&state, head, .open, .complete, &.{ historical, next_run })) == .wait_ms);
    _ = try expectReport(try observeChecks(&state, head, .open, .complete, &.{ historical, checkRun(4, .failure) }));
    try std.testing.expect(state.step(.{ .reported = .delivered }) == .wait_ms);
    try std.testing.expect((try observeChecks(&state, head, .open, .complete, &.{ historical, checkRun(4, .failure) })) == .wait_ms);
    try std.testing.expect((try observeChecks(&state, head, .open, .complete, &.{ historical, checkRun(4, .failure), checkRun(5, .pending) })) == .wait_ms);
    _ = try expectReport(try observeChecks(&state, head, .open, .complete, &.{ historical, checkRun(4, .failure), checkRun(5, .failure) }));
}

test "a failed Check Run wakes only after the same ID was pending on the current head" {
    const Cases = struct {
        prior_source: CheckSource = .check_run,
        current_source: CheckSource = .check_run,
        prior_state: CheckState = .pending,
        current_state: CheckState = .failure,
        prior_checks: Coverage = .complete,
        current_checks: Coverage = .complete,
        reviews: Coverage = .complete,
        same_head: bool = true,
        prior_failure: bool = true,
        at_capacity: bool = false,
        changed: ?Changes = null,
    };
    const head: Digest = @splat(0xab);
    var history = checkRun(max_check_runs + 1, .failure);
    history.source = .commit_status;
    for ([_]Cases{
        .{ .prior_source = .commit_status },
        .{ .current_source = .commit_status },
        .{ .prior_state = .failure },
        .{ .prior_state = .success },
        .{ .prior_state = .neutral },
        .{ .prior_state = .skipped },
        .{ .current_state = .pending },
        .{ .current_state = .success },
        .{ .current_state = .neutral },
        .{ .current_state = .skipped },
        .{ .prior_checks = .partial },
        .{ .current_checks = .partial },
        .{ .reviews = .partial, .changed = .{ .checks = true } },
        .{ .same_head = false, .changed = .{ .head = true } },
        .{ .prior_failure = false, .changed = .{ .checks = true } },
        .{ .at_capacity = true, .changed = .{ .checks = true } },
        .{ .changed = .{ .checks = true } },
    }) |scenario| {
        var state: Watch = .{ .pacing = .{}, .seed = 0 };
        const run_count: usize = if (scenario.at_capacity) max_check_runs else 1;
        const run_id = run_count;
        var prior: [max_check_runs + 1]Check = undefined;
        prior[0] = history;
        for (prior[1..run_count], 1..) |*check, index| check.* = checkRun(index, .pending);
        prior[run_count] = checkRun(run_id, scenario.prior_state);
        prior[run_count].source = scenario.prior_source;
        const first: usize = if (scenario.prior_failure) 0 else 1;
        try std.testing.expect((try observeChecks(&state, head, .open, scenario.prior_checks, prior[first .. run_count + 1])) == .wait_ms);

        var current = [_]Check{ history, checkRun(run_id, scenario.current_state) };
        current[1].source = scenario.current_source;
        var event = seen(testSnapshot(.open, .pending, .none), .complete);
        const current_head: Digest = if (scenario.same_head) head else @splat(0xcd);
        event.observed.observation.head_before = current_head;
        event.observed.observation.head_after = current_head;
        event.observed.observation.checks = current[first..];
        event.observed.observation.checks_coverage = scenario.current_checks;
        event.observed.observation.reviews_coverage = scenario.reviews;
        const decision = state.step(event);
        if (scenario.changed) |changed| {
            const reported = try expectReport(decision);
            try std.testing.expectEqual(changed, reported.changed);
            try std.testing.expectEqual(scenario.reviews, reported.coverage);
        } else {
            try std.testing.expect(decision == .wait_ms);
        }
    }
}

test "PRW-84 a watch that continues past a new head tracks that head's Check Runs, whatever became of the head report" {
    const old_head: Digest = @splat(0xab);
    const new_head: Digest = @splat(0xcd);
    for ([_]Watch.Report{ .delivered, .deferred }) |report| for ([_]Coverage{ .complete, .partial }) |first_coverage| {
        var state: Watch = .{ .pacing = .{}, .seed = 0 };
        try std.testing.expect((try observeChecks(&state, old_head, .open, .complete, &.{checkRun(1, .pending)})) == .wait_ms);
        // The new head's first observation already has one failed and one pending run; neither was pending on it.
        const moved = try expectReport(try observeChecks(&state, new_head, .open, first_coverage, &.{ checkRun(2, .failure), checkRun(3, .pending) }));
        try std.testing.expect(moved.changed.head);
        try std.testing.expect(state.step(.{ .reported = report }) == .wait_ms);
        const failed = try observeChecks(&state, new_head, .open, .complete, &.{ checkRun(2, .failure), checkRun(3, .failure) });
        if (first_coverage == .partial) {
            // A partial first look seeds nothing; the next complete look reports the aggregate it newly sees.
            _ = try expectReport(failed);
            continue;
        }
        // The aggregate was already failing, so only the run seen pending on this head can report the change.
        try std.testing.expectEqual(Checks.failing, moved.snapshot.checks);
        const reported = try expectReport(failed);
        try std.testing.expect(reported.changed.checks);
        try std.testing.expectEqual(report == .deferred, reported.changed.head);
        try std.testing.expect(state.step(.{ .reported = .delivered }) == .wait_ms);
        try std.testing.expect((try observeChecks(&state, new_head, .open, .complete, &.{ checkRun(2, .failure), checkRun(3, .failure) })) == .wait_ms);
    };
}
