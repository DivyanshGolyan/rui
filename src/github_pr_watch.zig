const discussion = @import("github_discussion.zig");
const discussion_compare = @import("github_discussion_compare.zig");
const std = @import("std");
const workflow_attempt = @import("github_workflow_attempt.zig");
const workflow_baseline = @import("github_workflow_attempt_baseline.zig");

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

pub const Digest = workflow_attempt.Digest;
pub const Identity = [32]u8;
pub const Lifecycle = enum { open, draft, closed, merged };
pub const Reviews = enum { none, pending, approved, changes_requested };
pub const Coverage = workflow_attempt.Coverage;
pub const RunConclusion = enum { success, failure, neutral, skipped, timed_out, cancelled, action_required, startup_failure, stale };
pub const RunState = union(enum) {
    queued,
    in_progress,
    waiting,
    requested,
    pending,
    completed: RunConclusion,
};
pub const CommitState = enum { pending, success, failure, @"error" };
pub const CheckState = union(enum) { check_run: RunState, commit_status: CommitState };
pub const observation_page_size = @import("github_rest_link.zig").page_size;
pub const observation_page_limit = 10;

pub const Check = struct {
    id: u64,
    state: CheckState,
};

pub const ObservedCheck = struct {
    id: u64,
    data: union(enum) { check_run: RunState, commit_status: struct {
        context: Identity,
        created_at: i64,
        state: CommitState,
    } },
};

pub const ReviewDecision = enum { approved, changes_requested, dismissed, comment };
pub const Review = struct {
    reviewer: Identity,
    submitted_at: i64,
    id: u64,
    decision: ReviewDecision,
    applicable: bool,
};

pub const Metadata = struct {
    title: ?Identity = null,
    body: ?Identity = null,
    labels: ?[]const u64 = null,
    assignees: ?[]const u64 = null,
    milestone: ?Milestone = null,
    locked: ?bool = null,
    base: ?Base = null,
    mergeable: ?bool = null,
    merge_state: ?MergeState = null,
    auto_merge: ?AutoMerge = null,
    queue: ?QueueMembership = null,

    pub fn retainSets(self: Metadata, sets: *MetadataSets) Metadata {
        var retained = self;
        inline for (.{ "labels", "assignees" }) |name| {
            if (@field(self, name)) |ids| @field(retained, name) = sets.retain(name, ids);
        }
        return retained;
    }

    fn eventCapacity(self: *const Metadata, next: *const Metadata) usize {
        const scalar_events = 8;
        const queue_replacement_events = 2;
        return scalar_events + queue_replacement_events +
            setChangeCapacity(self.labels, next.labels) + setChangeCapacity(self.assignees, next.assignees);
    }

    fn setChangeCapacity(before: ?[]const u64, after: ?[]const u64) usize {
        const old = before orelse return 0;
        const seen = after orelse return 0;
        return old.len + seen.len;
    }
};

pub const MetadataSets = struct {
    labels: [observation_page_size]u64 = undefined,
    assignees: [observation_page_size]u64 = undefined,

    fn retain(self: *MetadataSets, comptime name: []const u8, ids: []const u64) []const u64 {
        const retained = @field(self, name)[0..ids.len];
        @memmove(retained, ids);
        return retained;
    }
};

pub const Milestone = union(enum) { none, id: u64 };
pub const MergeState = enum { behind, blocked, clean, dirty, draft, has_hooks, unstable };
pub const AutoMerge = enum { disabled, merge, squash, rebase };

pub const QueueState = enum { awaiting_checks, locked, mergeable, queued, unmergeable };
pub const QueueEntry = struct { id: Identity, state: QueueState };
pub const QueueMembership = union(enum) { absent, entry: QueueEntry };

pub const Base = struct {
    repository_id: u64,
    ref: Identity,
    sha: Digest,

    pub fn sameTarget(self: Base, other: Base) bool {
        return self.repository_id == other.repository_id and std.mem.eql(u8, &self.ref, &other.ref);
    }
};

pub const AttemptSample = struct {
    coverage: Coverage = .partial,
    attribution_incomplete: bool = false,
    current: []const workflow_attempt.Attempt = &.{},
    exact: []const workflow_attempt.Attempt = &.{},
};

pub const AttemptTracker = workflow_baseline.Baseline(observation_page_size * observation_page_limit);

pub const Observation = struct {
    observed_at: i64,
    head_before: Digest,
    head_after: Digest,
    lifecycle: Lifecycle,
    checks: []const ObservedCheck,
    runs_coverage: Coverage,
    statuses_coverage: Coverage,
    reviews: []const Review,
    reviews_coverage: Coverage,
    review_requested: bool,
    metadata: Metadata = .{},
    attempts: AttemptSample = .{},
    discussion_samples: []const discussion_compare.Sample = &.{},
};

fn newer(time: i64, id: u64, other_time: i64, other_id: u64) bool {
    return time > other_time or (time == other_time and id > other_id);
}

fn reduceReviews(reviews: []const Review, requested: bool) Reviews {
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
    resource_exhausted,

    pub fn succeeds(self: Outcome) bool {
        return switch (self) {
            .changed, .closed, .merged, .no_change => true,
            else => false,
        };
    }
};

const SetChange = struct { id: u64, membership: enum { added, removed } };

pub const Change = struct {
    observed_at: i64,
    head: Digest,
    detail: union(enum) {
        head_changed: void,
        lifecycle_changed: Lifecycle,
        workflow_coverage_changed: Coverage,
        workflow_attempt_changed: workflow_attempt.Attempt,
        check_changed: struct { check: Check, previous: ?CheckState },
        reviews_changed: Reviews,
        title_edited: void,
        description_edited: void,
        label_changed: SetChange,
        assignee_changed: SetChange,
        milestone_changed: Milestone,
        conversation_lock_changed: bool,
        base_retargeted: struct { repository_id: u64, ref: Identity },
        conflict_changed: enum { appeared, cleared },
        merge_state_changed: MergeState,
        auto_merge_changed: AutoMerge,
        queue_entry_added: QueueEntry,
        queue_entry_state_changed: QueueEntry,
        queue_entry_removed: Identity,
        discussion: *const discussion_compare.Event,
    },
};

pub const Credential = enum { discovery, token };

pub fn credentialFailure(credential: Credential, err: anyerror) error{Cancelled}!Outcome {
    if (err == error.Cancelled) return error.Cancelled;
    if (err == error.GhUnavailable) return .gh_unavailable;
    return switch (credential) {
        .discovery => .account_discovery_failed,
        .token => .account_unavailable,
    };
}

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
    schedule: Schedule,
    allocator: std.mem.Allocator,
    pull: ?struct { head: Digest, lifecycle: Lifecycle } = null,
    reviews: ?Reviews = null,
    metadata: Metadata = .{},
    metadata_sets: ?*MetadataSets = null,
    attempt_tracker: ?*AttemptTracker = null,
    workflow_coverage: ?Coverage = null,
    history: History,
    runs_seeded: bool = false,
    statuses_seeded: bool = false,
    discussion_state: ?discussion_compare.State = null,
    discussion_events: []discussion_compare.Event = &.{},
    discussion_ids: discussion.IdBytes = .{ .buffer = null },
    staged: []Change = &.{},
    staged_len: usize = 0,
    stream: ?*Stream = null,

    const Stream = struct { writer: *std.Io.Writer, count: *usize };

    const max_discussion_events = 512;
    const max_discussion_pending_bytes = 96 * 1024;
    const max_discussion_scopes = 192;
    const max_discussion_records = 512;
    const max_discussion_baseline_bytes = 192 * 1024;

    pub const max_source_history = 61 * observation_page_size * observation_page_limit;

    pub const Status = struct { id: u64, created_at: i64, state: CommitState };

    pub const History = struct {
        context: *anyopaque,
        runFn: *const fn (*anyopaque, u64) anyerror!?RunState,
        putRunFn: *const fn (*anyopaque, u64, RunState) anyerror!void,
        statusFn: *const fn (*anyopaque, *const Identity) anyerror!?Status,
        putStatusFn: *const fn (*anyopaque, *const Identity, Status) anyerror!void,
        clearStatusesFn: *const fn (*anyopaque) anyerror!void,

        pub fn of(pointer: anytype) History {
            const Pointer = @TypeOf(pointer);
            const Adapter = struct {
                fn run(context: *anyopaque, id: u64) anyerror!?RunState {
                    const impl: Pointer = @ptrCast(@alignCast(context));
                    return impl.run(id);
                }

                fn putRun(context: *anyopaque, id: u64, state: RunState) anyerror!void {
                    const impl: Pointer = @ptrCast(@alignCast(context));
                    return impl.putRun(id, state);
                }

                fn status(context: *anyopaque, key: *const Identity) anyerror!?Status {
                    const impl: Pointer = @ptrCast(@alignCast(context));
                    return impl.status(key);
                }

                fn putStatus(context: *anyopaque, key: *const Identity, state: Status) anyerror!void {
                    const impl: Pointer = @ptrCast(@alignCast(context));
                    return impl.putStatus(key, state);
                }

                fn clearStatuses(context: *anyopaque) anyerror!void {
                    const impl: Pointer = @ptrCast(@alignCast(context));
                    return impl.clearStatuses();
                }
            };
            return .{
                .context = pointer,
                .runFn = Adapter.run,
                .putRunFn = Adapter.putRun,
                .statusFn = Adapter.status,
                .putStatusFn = Adapter.putStatus,
                .clearStatusesFn = Adapter.clearStatuses,
            };
        }
    };

    pub const Fault = enum {
        revoked,
        inaccessible,
        budget_exhausted,
        rate_limited,
        transient,

        pub fn of(err: anyerror) error{Cancelled}!Fault {
            return switch (err) {
                error.Cancelled => error.Cancelled,
                error.AuthenticationFailed, error.IdentityMismatch => .revoked,
                error.AccessDenied => .inaccessible,
                error.RequestBudgetExhausted => .budget_exhausted,
                error.RateLimited => .rate_limited,
                else => .transient,
            };
        }
    };
    pub const Report = enum { delivered, held, deferred, unavailable };

    pub const Event = union(enum) {
        expired,
        retry_report,
        reported: Report,
        observed: struct { observation: Observation, seen_at: i64, remaining_ms: u64, retry_at: ?i64 = null },
        failed: struct { fault: Fault, retry_at: ?i64 = null, seen_at: i64, remaining_ms: u64 },
    };

    pub const End = struct {
        outcome: Outcome,
        change: ?Change = null,
        retry_at: ?i64 = null,
        undelivered_events: usize = 0,
    };
    pub const Decision = union(enum) { wait_ms: u64, retry_ms: u64, report: Change, end: End };

    pub fn init(allocator: std.mem.Allocator, pacing: Pacing, seed: u64, history: History) Watch {
        return .{
            .allocator = allocator,
            .schedule = .init(pacing, seed),
            .history = history,
        };
    }

    pub fn writeCheckpoint(self: *const Watch, encoder: anytype) !void {
        inline for (.{ "pull", "reviews", "workflow_coverage", "runs_seeded", "statuses_seeded" }) |name| try encoder.write(@field(self, name));
        try encoder.write(self.metadata);
        try encoder.write(self.attempt_tracker != null);
        if (self.attempt_tracker) |tracker| {
            try encoder.write(tracker.head);
            try encoder.count(tracker.len);
            for (tracker.entries[0..tracker.len]) |row| try encoder.write(row);
        }
        try encoder.write(self.discussion_state != null);
        if (self.discussion_state) |*state| try state.writeCheckpoint(encoder);
    }

    pub fn readCheckpoint(self: *Watch, d: anytype) !void {
        inline for (.{ "pull", "reviews", "workflow_coverage", "runs_seeded", "statuses_seeded" }) |name| @field(self, name) = try d.read(@FieldType(Watch, name));
        inline for (@typeInfo(Metadata).@"struct".field_names) |name| {
            const T = @FieldType(Metadata, name);
            if (T == ?[]const u64) {
                if (try d.read(bool)) {
                    const n = try d.count(observation_page_size);
                    if (self.metadata_sets == null) self.metadata_sets = try self.allocator.create(MetadataSets);
                    const ids = @field(self.metadata_sets.?, name)[0..n];
                    for (ids) |*id| id.* = try d.read(u64);
                    @field(self.metadata, name) = ids;
                }
            } else @field(self.metadata, name) = try d.read(T);
        }
        if (try d.read(bool)) {
            const tracker = try self.allocator.create(AttemptTracker);
            self.attempt_tracker = tracker;
            tracker.head = try d.read(@TypeOf(tracker.head));
            tracker.len = try d.count(tracker.entries.len);
            for (tracker.entries[0..tracker.len]) |*entry| entry.* = try d.read(@TypeOf(entry.*));
        }
        if (try d.read(bool)) {
            const state = try self.discussionState();
            try state.readCheckpoint(d);
        }
    }

    pub fn deinit(self: *Watch) void {
        if (self.attempt_tracker) |tracker| self.allocator.destroy(tracker);
        self.allocator.free(self.staged);
        self.allocator.free(self.discussion_events);
        if (self.discussion_ids.buffer) |bytes| self.allocator.free(bytes);
        if (self.discussion_state) |*state| state.deinit();
        if (self.metadata_sets) |sets| self.allocator.destroy(sets);
    }

    pub fn hasDiscussionObservation(self: *const Watch) bool {
        return self.discussion_state != null;
    }

    pub fn attemptBaseline(self: *const Watch) *const AttemptTracker {
        return self.attempt_tracker orelse &AttemptTracker.empty;
    }

    pub fn step(self: *Watch, event: Event) Decision {
        const decision = switch (event) {
            .expired => self.schedule.step(.expired),
            .retry_report => self.schedule.step(.retry_report),
            .reported => |report| self.schedule.step(.{ .reported = report }),
            .observed => |observed| blk: {
                const observation = observed.observation;
                if (!std.mem.eql(u8, &observation.head_before, &observation.head_after)) return self.step(.{ .failed = .{
                    .fault = .transient,
                    .seen_at = observed.seen_at,
                    .remaining_ms = observed.remaining_ms,
                } });
                std.debug.assert(self.schedule.remaining == 0);
                self.staged_len = 0;
                self.observe(observation) catch {
                    break :blk self.schedule.exhausted(self.staged_len);
                };
                break :blk self.schedule.observed(observation.lifecycle, observed.retry_at, observed.seen_at, self.staged_len);
            },
            .failed => |failed| blk: {
                self.omitDiscussion();
                break :blk self.schedule.failed(failed.fault, failed.retry_at, failed.seen_at, failed.remaining_ms);
            },
        };
        if (self.schedule.remaining == 0) self.discussion_ids.used = 0;
        return switch (decision) {
            .wait_ms => |wait| .{ .wait_ms = wait },
            .retry_ms => |wait| .{ .retry_ms = wait },
            .report => .{ .report = self.pending() },
            .end => |ending| .{ .end = if (ending.outcome == .changed) .{
                .outcome = .changed,
                .change = self.pending(),
                .undelivered_events = ending.undelivered_events,
            } else ending },
        };
    }

    pub fn omitDiscussion(self: *Watch) void {
        if (self.discussion_state) |*state| state.omit(&.{});
    }

    pub fn stageObservation(self: *Watch, observation: Observation, writer: *std.Io.Writer, count: *usize) !void {
        std.debug.assert(self.schedule.remaining == 0);
        std.debug.assert(self.stream == null);
        count.* = 0;
        var stream: Stream = .{ .writer = writer, .count = count };
        self.stream = &stream;
        defer self.stream = null;
        defer self.discussion_ids.used = 0;
        try self.observe(observation);
    }

    fn observe(self: *Watch, observation: Observation) !void {
        const change: Change = .{ .observed_at = observation.observed_at, .head = observation.head_after, .detail = undefined };
        const terminal = observation.lifecycle == .closed or observation.lifecycle == .merged;
        if (terminal and self.pull == null) return;
        if (self.metadata_sets == null and (observation.metadata.labels != null or observation.metadata.assignees != null)) {
            self.metadata_sets = try self.allocator.create(MetadataSets);
        }
        const capacity = observation.checks.len + 5 + self.metadata.eventCapacity(&observation.metadata);
        if (self.stream == null and capacity > self.staged.len) self.staged = try self.allocator.realloc(self.staged, capacity);
        const same_head = if (self.pull) |old| std.mem.eql(u8, &old.head, &change.head) else false;
        if (self.pull) |old| {
            if (!same_head) {
                try self.stage(change, .{ .head_changed = {} });
                try self.history.clearStatusesFn(self.history.context);
            }
            if (!terminal and old.lifecycle != observation.lifecycle) try self.stage(change, .{ .lifecycle_changed = observation.lifecycle });
        }
        self.pull = .{ .head = change.head, .lifecycle = observation.lifecycle };

        if (observation.runs_coverage == .complete) try self.observeRuns(change, observation.checks);
        if (observation.statuses_coverage == .complete) try self.observeStatuses(change, observation.checks);
        if (observation.reviews_coverage == .complete) {
            const reviews = reduceReviews(observation.reviews, observation.review_requested);
            if (self.reviews) |old| {
                if (old != reviews) try self.stage(change, .{ .reviews_changed = reviews });
            }
            self.reviews = reviews;
        }
        try self.observeMetadata(change, &observation.metadata);
        try self.observeDiscussion(change, observation.discussion_samples);
        try self.observeAttempts(change, observation.attempts, same_head, terminal);
    }

    fn observeAttempts(self: *Watch, change: Change, sample_: AttemptSample, same_head: bool, terminal: bool) !void {
        if (!same_head) if (self.attempt_tracker) |tracker| tracker.init();
        const bound = sample_.current.len + sample_.exact.len;
        var coverage: Coverage = .partial;
        var changes: []const workflow_attempt.Attempt = &.{};
        var buffer: []workflow_attempt.Attempt = &.{};
        defer self.allocator.free(buffer);
        if (sample_.coverage == .complete) accepted: {
            const needed = self.staged_len + bound + 1;
            if (self.stream == null and needed > self.staged.len) self.staged = self.allocator.realloc(self.staged, needed) catch break :accepted;
            buffer = self.allocator.alloc(workflow_attempt.Attempt, bound) catch break :accepted;
            const tracker = self.attempt_tracker orelse blk: {
                const allocated = self.allocator.create(AttemptTracker) catch break :accepted;
                allocated.init();
                self.attempt_tracker = allocated;
                break :blk allocated;
            };
            if (same_head and self.workflow_coverage == .partial and !tracker.hasHead(change.head)) tracker.seedHead(change.head);
            changes = tracker.observe(change.head, sample_.coverage, sample_.current, sample_.exact, buffer) catch break :accepted;
            coverage = if (sample_.attribution_incomplete) .partial else .complete;
        }
        if (!terminal) {
            if (same_head) if (self.workflow_coverage) |previous| {
                if (previous != coverage) try self.stage(change, .{ .workflow_coverage_changed = coverage });
            };
            self.workflow_coverage = coverage;
        }
        for (changes) |attempt| try self.stage(change, .{ .workflow_attempt_changed = attempt });
    }

    fn observeDiscussion(self: *Watch, change: Change, samples: []const discussion_compare.Sample) !void {
        if (samples.len == 0) {
            if (self.discussion_state) |*state| state.omit(samples);
            return;
        }
        self.reserveDiscussion() catch {
            if (self.discussion_state) |*state| state.omit(&.{});
            return;
        };
        const state = &self.discussion_state.?;
        if (samples[0].scope == .decision) state.bind(samples[0].scope.decision) catch {
            state.omit(&.{});
            return;
        };
        var used: usize = 0;
        for (samples) |discussion_sample| {
            const staged = state.observe(discussion_sample, self.discussion_events[used..], &self.discussion_ids) catch {
                state.disarm(discussion_sample.scope);
                continue;
            };
            for (staged) |*event| try self.stage(change, .{ .discussion = event });
            used += staged.len;
        }
        state.omit(samples);
    }

    fn reserveDiscussion(self: *Watch) !void {
        const capacity = self.staged_len + max_discussion_events + 1;
        if (self.stream == null and capacity > self.staged.len) self.staged = try self.allocator.realloc(self.staged, capacity);
        if (self.discussion_events.len == 0) self.discussion_events = try self.allocator.alloc(discussion_compare.Event, max_discussion_events);
        if (self.discussion_ids.buffer == null) self.discussion_ids.buffer = try self.allocator.alloc(u8, max_discussion_pending_bytes);
        _ = try self.discussionState();
    }

    fn discussionState(self: *Watch) !*discussion_compare.State {
        if (self.discussion_state == null) self.discussion_state = try discussion_compare.State.init(
            self.allocator,
            max_discussion_scopes,
            max_discussion_records,
            max_discussion_baseline_bytes,
        );
        return &self.discussion_state.?;
    }

    fn observeMetadata(self: *Watch, change: Change, seen: *const Metadata) !void {
        if (seen.base) |base| {
            if (self.metadata.base) |old| if (!old.sameTarget(base))
                try self.stage(change, .{ .base_retargeted = .{ .repository_id = base.repository_id, .ref = base.ref } });
            self.metadata.base = base;
        }
        if (seen.mergeable) |mergeable| {
            if (self.metadata.mergeable) |old| if (old != mergeable)
                try self.stage(change, .{ .conflict_changed = if (mergeable) .cleared else .appeared });
            self.metadata.mergeable = mergeable;
        }
        if (seen.merge_state) |state| {
            if (self.metadata.merge_state) |old| if (old != state) try self.stage(change, .{ .merge_state_changed = state });
            self.metadata.merge_state = state;
        }
        if (seen.auto_merge) |mode| {
            if (self.metadata.auto_merge) |old| if (old != mode) try self.stage(change, .{ .auto_merge_changed = mode });
            self.metadata.auto_merge = mode;
        }
        if (seen.title) |digest| {
            if (self.metadata.title) |old| if (!std.mem.eql(u8, &old, &digest)) try self.stage(change, .{ .title_edited = {} });
            self.metadata.title = digest;
        }
        if (seen.body) |digest| {
            if (self.metadata.body) |old| if (!std.mem.eql(u8, &old, &digest)) try self.stage(change, .{ .description_edited = {} });
            self.metadata.body = digest;
        }
        if (seen.labels) |ids| {
            if (self.metadata.labels) |old| try self.stageSetChanges(change, .label_changed, old, ids);
            self.metadata.labels = self.metadata_sets.?.retain("labels", ids);
        }
        if (seen.assignees) |ids| {
            if (self.metadata.assignees) |old| try self.stageSetChanges(change, .assignee_changed, old, ids);
            self.metadata.assignees = self.metadata_sets.?.retain("assignees", ids);
        }
        if (seen.milestone) |milestone| {
            if (self.metadata.milestone) |old| if (!std.meta.eql(old, milestone)) try self.stage(change, .{ .milestone_changed = milestone });
            self.metadata.milestone = milestone;
        }
        if (seen.queue) |membership| try self.observeQueue(change, membership);
        if (seen.locked) |locked| {
            if (self.metadata.locked) |old| if (old != locked) try self.stage(change, .{ .conversation_lock_changed = locked });
            self.metadata.locked = locked;
        }
    }

    fn observeQueue(self: *Watch, change: Change, seen: QueueMembership) !void {
        if (self.metadata.queue) |previous| {
            const old = if (previous == .entry) previous.entry else null;
            const next = if (seen == .entry) seen.entry else null;
            if (old != null and next != null and std.mem.eql(u8, &old.?.id, &next.?.id)) {
                if (old.?.state != next.?.state) try self.stage(change, .{ .queue_entry_state_changed = next.? });
            } else {
                if (old) |entry| try self.stage(change, .{ .queue_entry_removed = entry.id });
                if (next) |entry| try self.stage(change, .{ .queue_entry_added = entry });
            }
        }
        self.metadata.queue = seen;
    }

    fn stageSetChanges(self: *Watch, change: Change, kind: enum { label_changed, assignee_changed }, before: []const u64, after: []const u64) !void {
        var i: usize = 0;
        var j: usize = 0;
        while (i < before.len or j < after.len) {
            const item: SetChange = item: {
                if (j == after.len or (i < before.len and before[i] < after[j])) {
                    defer i += 1;
                    break :item .{ .id = before[i], .membership = .removed };
                }
                if (i == before.len or after[j] < before[i]) {
                    defer j += 1;
                    break :item .{ .id = after[j], .membership = .added };
                }
                i += 1;
                j += 1;
                continue;
            };
            try self.stage(change, switch (kind) {
                .label_changed => .{ .label_changed = item },
                .assignee_changed => .{ .assignee_changed = item },
            });
        }
    }

    fn observeRuns(self: *Watch, change: Change, checks: []const ObservedCheck) !void {
        for (checks) |check| {
            if (check.data != .check_run) continue;
            const state = check.data.check_run;
            const previous = try self.history.runFn(self.history.context, check.id);
            if (previous) |old| if (std.meta.eql(old, state)) continue;
            try self.history.putRunFn(self.history.context, check.id, state);
            if (state == .completed and state.completed == .skipped) continue;
            if (self.runs_seeded) try self.stage(change, .{ .check_changed = .{
                .check = .{ .id = check.id, .state = .{ .check_run = state } },
                .previous = if (previous) |old| .{ .check_run = old } else null,
            } });
        }
        self.runs_seeded = true;
    }

    fn observeStatuses(self: *Watch, change: Change, checks: []const ObservedCheck) !void {
        var newest: std.StringHashMap(usize) = .init(self.allocator);
        defer newest.deinit();
        for (checks, 0..) |*check, index| {
            if (check.data != .commit_status) continue;
            const data = check.data.commit_status;
            const entry = try newest.getOrPut(&check.data.commit_status.context);
            if (entry.found_existing) {
                const other = checks[entry.value_ptr.*];
                if (!newer(data.created_at, check.id, other.data.commit_status.created_at, other.id)) continue;
            }
            entry.value_ptr.* = index;
        }
        for (checks, 0..) |check, index| {
            if (check.data != .commit_status) continue;
            const data = check.data.commit_status;
            if (newest.get(&data.context).? != index) continue;
            const previous = try self.history.statusFn(self.history.context, &data.context);
            if (previous) |old| {
                if (!newer(data.created_at, check.id, old.created_at, old.id)) continue;
            }
            const status: Status = .{ .id = check.id, .created_at = data.created_at, .state = data.state };
            try self.history.putStatusFn(self.history.context, &data.context, status);
            if (self.statuses_seeded and (previous == null or previous.?.state != data.state)) try self.stage(change, .{ .check_changed = .{
                .check = .{ .id = check.id, .state = .{ .commit_status = data.state } },
                .previous = if (previous) |old| .{ .commit_status = old.state } else null,
            } });
        }
        self.statuses_seeded = true;
    }

    fn stage(self: *Watch, change: Change, detail: @FieldType(Change, "detail")) !void {
        var value = change;
        value.detail = detail;
        if (self.stream) |stream| {
            var buffer: [max_event_bytes]u8 = undefined;
            var out: std.Io.Writer = .fixed(&buffer);
            try writeEvent(&out, value);
            var prefix: [2]u8 = undefined;
            std.mem.writeInt(u16, &prefix, @intCast(out.buffered().len), .little);
            try stream.writer.writeAll(&prefix);
            try stream.writer.writeAll(out.buffered());
            try stream.writer.flush();
            stream.count.* += 1;
            return;
        }
        self.staged[self.staged_len] = value;
        self.staged_len += 1;
    }

    fn pending(self: *const Watch) Change {
        return self.staged[self.staged_len - self.schedule.remaining];
    }
};

pub const Schedule = struct {
    pacing: Pacing,
    seed: u64,
    remaining: usize = 0,
    ending: ?Watch.End = null,
    failures: u8 = 0,
    poll_hold_ms: u64 = 0,

    pub const Event = union(enum) { expired, retry_report, reported: Watch.Report };
    pub const Decision = union(enum) { wait_ms: u64, retry_ms: u64, report, end: Watch.End };

    pub fn init(pacing: Pacing, seed: u64) Schedule {
        return .{ .pacing = pacing, .seed = seed };
    }

    pub fn step(self: *Schedule, event: Event) Decision {
        switch (event) {
            .expired => return .{ .end = self.expire() },
            .retry_report => return self.ready(),
            .reported => |report| {
                std.debug.assert(self.remaining != 0);
                switch (report) {
                    .held => if (self.ending == null) return .{ .end = .{ .outcome = .changed } },
                    .delivered => {},
                    .deferred => return .{ .retry_ms = self.pacing.second_ms },
                    .unavailable => return .{ .end = self.expire() },
                }
                self.remaining -= 1;
                return self.ready();
            },
        }
    }

    pub fn observed(self: *Schedule, lifecycle: Lifecycle, retry_at: ?i64, seen_at: i64, count: usize) Decision {
        std.debug.assert(self.remaining == 0);
        self.remaining = count;
        self.failures = 0;
        self.poll_hold_ms = if (retry_at != null) self.backoffMs(retry_at, seen_at) else 0;
        return switch (lifecycle) {
            .closed => self.finish(.{ .outcome = .closed }),
            .merged => self.finish(.{ .outcome = .merged }),
            .open, .draft => self.ready(),
        };
    }

    pub fn exhausted(self: *Schedule, committed: usize) Decision {
        self.remaining = committed;
        return self.finish(.{ .outcome = .resource_exhausted });
    }

    pub fn failed(self: *Schedule, fault: Watch.Fault, retry_at: ?i64, seen_at: i64, remaining_ms: u64) Decision {
        switch (fault) {
            .revoked => return self.finish(.{ .outcome = .revoked }),
            .inaccessible => return self.finish(.{ .outcome = .pr_inaccessible }),
            .budget_exhausted => return .{ .wait_ms = self.pacing.budget_wait_ms + self.jitter(self.pacing.budget_wait_ms) },
            .rate_limited, .transient => {
                self.failures +|= 1;
                const limited = fault == .rate_limited;
                const hold_ms = self.backoffMs(retry_at, seen_at);
                if (limited and retry_at != null and hold_ms >= remaining_ms) return self.finish(.{ .outcome = .rate_limited, .retry_at = retry_at });
                if (self.failures >= max_failures) return self.finish(.{ .outcome = if (limited) .rate_limited else .network_failure, .retry_at = retry_at });
                return .{ .wait_ms = hold_ms };
            },
        }
    }

    fn expire(self: *const Schedule) Watch.End {
        if (self.ending) |ending| {
            var result = ending;
            result.undelivered_events = self.remaining;
            return result;
        }
        if (self.remaining != 0) return .{ .outcome = .changed, .undelivered_events = self.remaining - 1 };
        return .{ .outcome = .no_change };
    }

    fn finish(self: *Schedule, ending: Watch.End) Decision {
        self.ending = ending;
        return self.ready();
    }

    fn ready(self: *const Schedule) Decision {
        if (self.remaining != 0) return .report;
        if (self.ending) |ending| return .{ .end = ending };
        return self.polled();
    }

    fn polled(self: *const Schedule) Decision {
        return .{ .wait_ms = @max(self.poll_hold_ms, self.pacing.poll_ms + self.jitter(self.pacing.poll_jitter_ms)) };
    }

    fn jitter(self: *const Schedule, modulus: u64) u64 {
        return if (modulus == 0) 0 else self.seed % modulus;
    }

    fn backoffMs(self: *const Schedule, retry_at: ?i64, seen_at: i64) u64 {
        const seconds: u64 = if (retry_at) |when|
            @intCast(@max(1, @min(max_retry_seconds, when - seen_at)))
        else
            @as(u64, 1) << @intCast(@min(self.failures, 6));
        return seconds * self.pacing.second_ms + self.jitter(self.pacing.second_ms);
    }
};

pub const max_resolution_bytes = 8192;

pub const max_event_bytes = max_resolution_bytes - 128;

pub fn encodeOutcome(buffer: []u8, ending: Watch.End) error{NoSpaceLeft}![]const u8 {
    return encode(buffer, ending, null) catch error.NoSpaceLeft;
}

pub fn encodeDelivery(buffer: []u8, ending: Watch.End, event_json: ?[]const u8) error{NoSpaceLeft}![]const u8 {
    return encode(buffer, ending, event_json) catch error.NoSpaceLeft;
}

fn encode(buffer: []u8, ending: Watch.End, event_json: ?[]const u8) std.Io.Writer.Error![]const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    try out.print("{{\"outcome\":\"{s}\"", .{@tagName(ending.outcome)});
    if (event_json) |json| {
        try out.writeAll(",\"event\":");
        try out.writeAll(json);
    } else if (ending.change) |change| {
        try out.writeAll(",\"event\":");
        try writeEvent(&out, change);
    }
    if (ending.undelivered_events != 0) try out.print(",\"undelivered_events\":{d}", .{ending.undelivered_events});
    if (ending.outcome == .rate_limited) {
        if (ending.retry_at) |when| try out.print(",\"retry_at\":{d}", .{when}) else try out.writeAll(",\"retry_at\":null");
    }
    try out.writeByte('}');
    return out.buffered();
}

fn writeEvent(out: *std.Io.Writer, value: Change) std.Io.Writer.Error!void {
    try out.print("{{\"kind\":\"{s}\",\"observed_at\":{d},\"head_sha\":\"{x}\"", .{
        @tagName(value.detail), value.observed_at, &value.head,
    });
    switch (value.detail) {
        .head_changed, .title_edited, .description_edited => {},
        .discussion => |event| try writeDiscussion(out, event),
        .base_retargeted => |base| try out.print(",\"repository_id\":{d},\"ref_id\":\"{x}\"", .{ base.repository_id, &base.ref }),
        .conflict_changed => |state| try out.print(",\"conflict\":\"{s}\"", .{@tagName(state)}),
        .merge_state_changed => |state| try out.print(",\"merge_state\":\"{s}\"", .{@tagName(state)}),
        .queue_entry_added, .queue_entry_state_changed => |entry| try out.print(",\"entry_id\":\"{x}\",\"state\":\"{s}\"", .{ &entry.id, @tagName(entry.state) }),
        .queue_entry_removed => |id| try out.print(",\"entry_id\":\"{x}\"", .{&id}),
        .auto_merge_changed => |mode| try out.print(",\"auto_merge\":\"{s}\"", .{@tagName(mode)}),
        .label_changed, .assignee_changed => |item| try out.print(",\"id\":{d},\"membership\":\"{s}\"", .{ item.id, @tagName(item.membership) }),
        .milestone_changed => |milestone| switch (milestone) {
            .none => try out.writeAll(",\"milestone_id\":null"),
            .id => |id| try out.print(",\"milestone_id\":{d}", .{id}),
        },
        .conversation_lock_changed => |locked| try out.writeAll(if (locked) ",\"locked\":true" else ",\"locked\":false"),
        .lifecycle_changed => |lifecycle| try out.print(",\"lifecycle\":\"{s}\"", .{@tagName(lifecycle)}),
        .reviews_changed => |reviews| try out.print(",\"reviews\":\"{s}\"", .{@tagName(reviews)}),
        .workflow_coverage_changed => |coverage| try out.print(",\"coverage\":\"{s}\"", .{@tagName(coverage)}),
        .workflow_attempt_changed => |attempt| {
            try out.print(",\"run_id\":{d},\"attempt\":{d},\"status\":\"{s}\"", .{ @backingInt(attempt.key.run), @backingInt(attempt.key.number), @tagName(attempt.status) });
            if (attempt.conclusion) |conclusion| try out.print(",\"conclusion\":\"{s}\"", .{@tagName(conclusion)});
        },
        .check_changed => |transition| {
            try out.print(",\"source\":\"{s}\",\"id\":{d}", .{ @tagName(transition.check.state), transition.check.id });
            try writeCheckState(out, "", transition.check.state);
            if (transition.previous) |prior| try writeCheckState(out, "previous_", prior);
        },
    }
    try out.writeByte('}');
}

fn writeDiscussion(out: *std.Io.Writer, event: *const discussion_compare.Event) std.Io.Writer.Error!void {
    try out.print(",\"change\":\"{s}\",\"subject\":\"{s}\",\"details\":", .{ @tagName(event.change), @tagName(event.subject) });
    switch (event.subject) {
        .review_request => |row| try writeDiscussionFields(out, .{ .id = row.id.bytes(), .reviewer = wireActor(row.reviewer) }),
        .review => |row| try writeDiscussionFields(out, .{ .id = row.id.bytes(), .state = row.state }),
        .thread => |row| try writeDiscussionFields(out, .{ .id = row.id.bytes(), .resolved = row.resolved, .outdated = row.outdated }),
        .conversation => |id| try writeDiscussionFields(out, .{ .id = id.bytes() }),
        .inline_comment => |row| try writeDiscussionFields(out, .{
            .id = row.id.bytes(),
            .thread_id = row.thread.bytes(),
            .review_id = if (row.review) |id| id.bytes() else null,
            .reply_to_id = if (row.reply_to) |id| id.bytes() else null,
        }),
        .reaction => |row| try writeDiscussionFields(out, .{
            .id = row.id.bytes(),
            .target_kind = std.meta.activeTag(row.target),
            .target_id = switch (row.target) {
                inline else => |id| id.bytes(),
            },
            .emoji = row.emoji,
            .actor = wireActor(row.actor),
        }),
        .decision => |decision| try writeDiscussionFields(out, .{ .decision = decision }),
    }
}

fn wireActor(actor: ?discussion.Actor) ?struct { kind: @FieldType(discussion.Actor, "kind"), id: []const u8 } {
    const value = actor orelse return null;
    return .{ .kind = value.kind, .id = value.id.bytes() };
}

fn writeDiscussionFields(out: *std.Io.Writer, fields: anytype) std.Io.Writer.Error!void {
    try std.json.Stringify.value(fields, .{}, out);
}

comptime {
    std.debug.assert(@sizeOf(Change) <= 1024);
    std.debug.assert(@sizeOf(Watch) <= 1024);
    std.debug.assert(@sizeOf(discussion_compare.Event) <= 1024);
    std.debug.assert(@sizeOf(discussion_compare.Record) <= 1024);
    std.debug.assert(4 * 2 * discussion.max_node_id_bytes + 512 <= max_resolution_bytes);
}

fn writeCheckState(out: *std.Io.Writer, prefix: []const u8, state: CheckState) std.Io.Writer.Error!void {
    switch (state) {
        .check_run => |run_state| {
            try out.print(",\"{s}status\":\"{s}\"", .{ prefix, @tagName(run_state) });
            if (run_state == .completed) try out.print(",\"{s}conclusion\":\"{s}\"", .{ prefix, @tagName(run_state.completed) });
        },
        .commit_status => |status| try out.print(",\"{s}state\":\"{s}\"", .{ prefix, @tagName(status) }),
    }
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

test "PRW-63 an account choice lists the sorted logins or asks for authentication" {
    var buffer: [max_resolution_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("{\"outcome\":\"auth_required\",\"host\":\"github.com\"}", try encodeAccountChoice(&buffer, &.{}));
    try std.testing.expectEqualStrings("{\"outcome\":\"account_required\",\"host\":\"github.com\",\"usernames\":[\"alice\",\"bob_2\"]}", try encodeAccountChoice(&buffer, &.{ "alice", "bob_2" }));
}

test "a gh that cannot run ends either credential step as gh_unavailable, a cancel passes on, and any other failure names the step" {
    const Row = struct { credential: Credential, err: anyerror, outcome: error{Cancelled}!Outcome };
    const rows = [_]Row{
        .{ .credential = .discovery, .err = error.GhUnavailable, .outcome = .gh_unavailable },
        .{ .credential = .token, .err = error.GhUnavailable, .outcome = .gh_unavailable },
        .{ .credential = .discovery, .err = error.Cancelled, .outcome = error.Cancelled },
        .{ .credential = .token, .err = error.Cancelled, .outcome = error.Cancelled },
        .{ .credential = .discovery, .err = error.AccountDiscoveryFailed, .outcome = .account_discovery_failed },
        .{ .credential = .discovery, .err = error.GhFailed, .outcome = .account_discovery_failed },
        .{ .credential = .discovery, .err = error.Timeout, .outcome = .account_discovery_failed },
        .{ .credential = .token, .err = error.InvalidToken, .outcome = .account_unavailable },
        .{ .credential = .token, .err = error.GhFailed, .outcome = .account_unavailable },
        .{ .credential = .token, .err = error.Timeout, .outcome = .account_unavailable },
    };
    for (rows) |row| try std.testing.expectEqual(row.outcome, credentialFailure(row.credential, row.err));
}

test "a failed poll names its fault: rejected credentials are revoked, a denied pull request is inaccessible, and anything unknown is transient" {
    const Row = struct { err: anyerror, fault: error{Cancelled}!Watch.Fault };
    const rows = [_]Row{
        .{ .err = error.Cancelled, .fault = error.Cancelled },
        .{ .err = error.AuthenticationFailed, .fault = .revoked },
        .{ .err = error.IdentityMismatch, .fault = .revoked },
        .{ .err = error.AccessDenied, .fault = .inaccessible },
        .{ .err = error.RequestBudgetExhausted, .fault = .budget_exhausted },
        .{ .err = error.RateLimited, .fault = .rate_limited },
        .{ .err = error.RequestFailed, .fault = .transient },
        .{ .err = error.InvalidPage, .fault = .transient },
        .{ .err = error.InvalidResponse, .fault = .transient },
        .{ .err = error.OutOfMemory, .fault = .transient },
        .{ .err = error.Timeout, .fault = .transient },
    };
    for (rows) |row| try std.testing.expectEqual(row.fault, Watch.Fault.of(row.err));
}

test "PRW-62 the largest typed events fit both the watcher and Action value limits" {
    const action_limit = @import("action_value_limits.zig").max_value_bytes;
    const change: Change = .{ .observed_at = std.math.minInt(i64), .head = @splat(0xab), .detail = .{
        .check_changed = .{ .check = .{ .id = std.math.maxInt(u64), .state = .{ .check_run = .{ .completed = .startup_failure } } }, .previous = .{ .check_run = .{ .completed = .action_required } } },
    } };
    var buffer: [max_resolution_bytes]u8 = undefined;
    const encoded = try encodeOutcome(&buffer, .{ .outcome = .changed, .change = change });
    try std.testing.expect(encoded.len < max_resolution_bytes and encoded.len < action_limit);
    try std.testing.expectEqualStrings("{\"outcome\":\"changed\",\"event\":{\"kind\":\"check_changed\",\"observed_at\":-9223372036854775808,\"head_sha\":\"abababababababababababababababababababab\",\"source\":\"check_run\",\"id\":18446744073709551615,\"status\":\"completed\",\"conclusion\":\"startup_failure\",\"previous_status\":\"completed\",\"previous_conclusion\":\"action_required\"}}", encoded);
    try std.testing.expectError(error.NoSpaceLeft, encodeOutcome(buffer[0 .. encoded.len - 1], .{ .outcome = .changed, .change = change }));
}
test "metadata retains overlapping set storage and distinguishes missing from empty" {
    var sets: MetadataSets = .{};
    sets.labels[0..3].* = .{ 1, 2, 3 };
    const observation: Metadata = .{ .labels = sets.labels[1..3], .locked = true };
    const first = observation.retainSets(&sets);
    try std.testing.expectEqualSlices(u64, &.{ 2, 3 }, first.labels.?);
    try std.testing.expectEqual(true, first.locked.?);
    try std.testing.expect(first.assignees == null);
    const empty: Metadata = .{ .assignees = &.{} };
    const next = empty.retainSets(&sets);
    try std.testing.expect(next.labels == null);
    try std.testing.expectEqual(0, next.assignees.?.len);
}
