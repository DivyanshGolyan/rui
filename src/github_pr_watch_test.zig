const discussion = @import("github_discussion.zig");
const discussion_compare = @import("github_discussion_compare.zig");
const std = @import("std");
const workflow_attempt = @import("github_workflow_attempt.zig");

const pr = @import("github_pr_watch.zig");
const TestFiles = @import("github_watch_history.zig").TestFiles;
const Digest = pr.Digest;
const Identity = pr.Identity;
const Lifecycle = pr.Lifecycle;
const Reviews = pr.Reviews;
const Coverage = pr.Coverage;
const RunState = pr.RunState;
const CommitState = pr.CommitState;
const CheckState = pr.CheckState;
const observation_page_size = pr.observation_page_size;
const ObservedCheck = pr.ObservedCheck;
const Review = pr.Review;
const Milestone = pr.Milestone;
const QueueEntry = pr.QueueEntry;
const Base = pr.Base;
const Outcome = pr.Outcome;
const Change = pr.Change;
const Watch = pr.Watch;
const max_resolution_bytes = pr.max_resolution_bytes;
const encodeOutcome = pr.encodeOutcome;

fn sample(head: Digest, lifecycle: Lifecycle, checks: []const ObservedCheck, coverage: Coverage) Watch.Event {
    return .{ .observed = .{ .seen_at = 1000, .remaining_ms = 60_000, .observation = .{
        .observed_at = 7,
        .head_before = head,
        .head_after = head,
        .lifecycle = lifecycle,
        .checks = checks,
        .runs_coverage = coverage,
        .statuses_coverage = coverage,
        .reviews = &.{},
        .reviews_coverage = .complete,
        .review_requested = false,
    } } };
}

fn run(id: u64, state: RunState) ObservedCheck {
    return .{ .id = id, .data = .{ .check_run = state } };
}

fn expectReport(decision: Watch.Decision) !Change {
    try std.testing.expect(decision == .report);
    return decision.report;
}

fn expectCheck(decision: Watch.Decision, check: ObservedCheck, previous: ?CheckState) !void {
    const change = try expectReport(decision);
    try std.testing.expect(change.detail == .check_changed);
    try std.testing.expectEqual(check.id, change.detail.check_changed.check.id);
    const state: CheckState = switch (check.data) {
        .check_run => |run_state| .{ .check_run = run_state },
        .commit_status => |status| .{ .commit_status = status.state },
    };
    try std.testing.expect(std.meta.eql(state, change.detail.check_changed.check.state));
    try std.testing.expect(std.meta.eql(previous, change.detail.check_changed.previous));
}

test "PRW-75 a complete baseline is silent and only confirmed per-ID check changes report" {
    var watch_files: TestFiles = undefined;
    try watch_files.init();
    defer watch_files.deinit();
    var watch = Watch.init(std.testing.allocator, .{}, 0, watch_files.history());
    defer watch.deinit();
    const head: Digest = @splat(0xab);
    const old = run(1, .{ .completed = .failure });
    const waiting = run(2, .pending);
    const failed = run(2, .{ .completed = .failure });
    const status = commitStatus(2, 1, .success);
    try std.testing.expect(watch.step(sample(head, .open, &.{old}, .partial)) == .wait_ms);
    try std.testing.expect(watch.step(sample(head, .open, &.{ old, waiting }, .complete)) == .wait_ms);
    try std.testing.expect(watch.step(sample(head, .open, &.{ old, failed }, .partial)) == .wait_ms);
    try std.testing.expect(watch.step(sample(head, .open, &.{old}, .complete)) == .wait_ms);
    try expectCheck(watch.step(sample(head, .open, &.{ old, failed, status }, .complete)), failed, .{ .check_run = waiting.data.check_run });
    try expectCheck(watch.step(.{ .reported = .delivered }), status, null);
    try std.testing.expect(watch.step(.{ .reported = .delivered }) == .wait_ms);
    try std.testing.expect(watch.step(sample(head, .open, &.{ old, failed, status }, .complete)) == .wait_ms);
    const queued = run(3, .queued);
    const running = run(3, .in_progress);
    const cancelled = run(3, .{ .completed = .cancelled });
    try expectCheck(watch.step(sample(head, .open, &.{queued}, .complete)), queued, null);
    _ = watch.step(.{ .reported = .delivered });
    try expectCheck(watch.step(sample(head, .open, &.{running}, .complete)), running, .{ .check_run = queued.data.check_run });
    _ = watch.step(.{ .reported = .delivered });
    try expectCheck(watch.step(sample(head, .open, &.{cancelled}, .complete)), cancelled, .{ .check_run = running.data.check_run });
    _ = watch.step(.{ .reported = .delivered });
}

test "PR watch records skipped runs without reporting them" {
    for ([_]Watch.Report{ .delivered, .held }) |disposition| {
        var watch_files: TestFiles = undefined;
        try watch_files.init();
        defer watch_files.deinit();
        var watch = Watch.init(std.testing.allocator, .loopback, 0, watch_files.history());
        defer watch.deinit();
        const head: Digest = @splat(0xab);
        const running = run(1, .in_progress);
        const skipped = run(1, .{ .completed = .skipped });
        const discovered_skip = run(2, .{ .completed = .skipped });
        const failed = run(2, .{ .completed = .failure });
        try std.testing.expect(watch.step(sample(head, .open, &.{running}, .complete)) == .wait_ms);
        try std.testing.expect(watch.step(sample(head, .open, &.{ skipped, discovered_skip }, .complete)) == .wait_ms);
        try std.testing.expect(watch.step(sample(head, .open, &.{ skipped, discovered_skip }, .complete)) == .wait_ms);
        try expectCheck(watch.step(sample(head, .open, &.{ run(3, .{ .completed = .skipped }), failed }, .complete)), failed, .{ .check_run = discovered_skip.data.check_run });
        const after = watch.step(.{ .reported = disposition });
        if (disposition == .held) {
            try std.testing.expectEqual(Outcome.changed, after.end.outcome);
            try std.testing.expectEqual(failed.id, after.end.change.?.detail.check_changed.check.id);
        } else {
            try std.testing.expect(after == .wait_ms);
            const ending = watch.step(sample(head, .merged, &.{run(4, .{ .completed = .skipped })}, .complete));
            try std.testing.expectEqual(Outcome.merged, ending.end.outcome);
        }
    }
}

fn commitStatus(id: u64, timestamp: i64, state: CommitState) ObservedCheck {
    return .{ .id = id, .data = .{ .commit_status = .{ .state = state, .created_at = timestamp, .context = @splat(1) } } };
}

test "PRW-86 the latest commit status per head and context reports only state changes" {
    var watch_files: TestFiles = undefined;
    try watch_files.init();
    defer watch_files.deinit();
    var watch = Watch.init(std.testing.allocator, .{}, 0, watch_files.history());
    defer watch.deinit();
    const head: Digest = @splat(0xab);
    const failure = commitStatus(1, 1, .failure);
    const repost = commitStatus(2, 2, .failure);
    const success = commitStatus(3, 2, .success);
    try std.testing.expect(watch.step(sample(head, .open, &.{failure}, .complete)) == .wait_ms);
    try std.testing.expect(watch.step(sample(head, .open, &.{ repost, failure }, .complete)) == .wait_ms);
    const queued_run = run(4, .queued);
    var partial = sample(head, .open, &.{ repost, success, queued_run }, .complete);
    partial.observed.observation.statuses_coverage = .partial;
    try expectCheck(watch.step(partial), queued_run, null);
    _ = watch.step(.{ .reported = .delivered });
    partial.observed.observation.statuses_coverage = .complete;
    partial.observed.observation.runs_coverage = .partial;
    try expectCheck(watch.step(partial), success, .{ .commit_status = .failure });
    _ = watch.step(.{ .reported = .delivered });
    try std.testing.expect(watch.step(sample(head, .open, &.{repost}, .complete)) == .wait_ms);

    const next_head: Digest = @splat(0xcd);
    const moved = try expectReport(watch.step(sample(next_head, .open, &.{success}, .complete)));
    try std.testing.expect(moved.detail == .head_changed);
    try expectCheck(watch.step(.{ .reported = .delivered }), success, null);
}

test "PRW-4 review events follow the latest applicable decisions across incomplete pages" {
    const alice: Identity = @splat(1);
    const bob: Identity = @splat(2);
    var reviews = [_]Review{
        .{ .reviewer = alice, .submitted_at = 1, .id = 1, .decision = .changes_requested, .applicable = true },
        .{ .reviewer = alice, .submitted_at = 2, .id = 2, .decision = .approved, .applicable = true },
        .{ .reviewer = alice, .submitted_at = 3, .id = 3, .decision = .comment, .applicable = true },
        .{ .reviewer = bob, .submitted_at = 1, .id = 4, .decision = .changes_requested, .applicable = true },
        .{ .reviewer = alice, .submitted_at = 4, .id = 5, .decision = .dismissed, .applicable = false },
    };
    var watch_files: TestFiles = undefined;
    try watch_files.init();
    defer watch_files.deinit();
    var watch = Watch.init(std.testing.allocator, .{}, 0, watch_files.history());
    defer watch.deinit();
    var event = sample(@splat(1), .open, &.{}, .complete);
    try std.testing.expect(watch.step(event) == .wait_ms);
    event.observed.observation.reviews = reviews[0..3];
    try std.testing.expectEqual(Reviews.approved, (try expectReport(watch.step(event))).detail.reviews_changed);
    _ = watch.step(.{ .reported = .delivered });
    event.observed.observation.reviews = &reviews;
    event.observed.observation.reviews_coverage = .partial;
    try std.testing.expect(watch.step(event) == .wait_ms);
    event.observed.observation.reviews_coverage = .complete;
    try std.testing.expectEqual(Reviews.changes_requested, (try expectReport(watch.step(event))).detail.reviews_changed);
    _ = watch.step(.{ .reported = .delivered });
    reviews[3].applicable = false;
    event.observed.observation.review_requested = true;
    try std.testing.expectEqual(Reviews.pending, (try expectReport(watch.step(event))).detail.reviews_changed);
    _ = watch.step(.{ .reported = .delivered });
    event.observed.observation.review_requested = false;
    try std.testing.expectEqual(Reviews.approved, (try expectReport(watch.step(event))).detail.reviews_changed);
    _ = watch.step(.{ .reported = .delivered });
    reviews[4].applicable = true;
    try std.testing.expectEqual(Reviews.none, (try expectReport(watch.step(event))).detail.reviews_changed);
}

test "PRW-82 deferred events retain their payload and order and precede the terminal result" {
    for ([_]Watch.Report{ .delivered, .held }) |disposition| {
        var watch_files: TestFiles = undefined;
        try watch_files.init();
        defer watch_files.deinit();
        var watch = Watch.init(std.testing.allocator, .loopback, 0, watch_files.history());
        defer watch.deinit();
        const head: Digest = @splat(0xab);
        const next_head: Digest = @splat(0xcd);
        try std.testing.expect(watch.step(sample(head, .open, &.{run(1, .pending)}, .complete)) == .wait_ms);
        const terminal = sample(next_head, .merged, &.{ run(1, .{ .completed = .success }), run(2, .{ .completed = .success }) }, .complete);
        const first = try expectReport(watch.step(terminal));
        try std.testing.expect(first.detail == .head_changed);
        try std.testing.expectEqual(next_head, first.head);
        if (disposition == .delivered) {
            try std.testing.expect(watch.step(.{ .reported = .deferred }) == .retry_ms);
            try std.testing.expectEqualDeep(first, try expectReport(watch.step(.retry_report)));
        }
        try expectCheck(watch.step(.{ .reported = disposition }), run(1, .{ .completed = .success }), .{ .check_run = .pending });
        try expectCheck(watch.step(.{ .reported = disposition }), run(2, .{ .completed = .success }), null);
        const end = watch.step(.{ .reported = disposition }).end;
        try std.testing.expectEqual(Outcome.merged, end.outcome);
        try std.testing.expectEqual(null, end.change);
        try std.testing.expectEqual(@as(usize, 0), end.undelivered_events);
    }
}

test "PRW-77 expiration returns the earliest deferred event or the terminal outcome" {
    const head: Digest = @splat(0xab);
    for ([_]Lifecycle{ .open, .merged, .closed }) |lifecycle| {
        var watch_files: TestFiles = undefined;
        try watch_files.init();
        defer watch_files.deinit();
        var watch = Watch.init(std.testing.allocator, .loopback, 0, watch_files.history());
        defer watch.deinit();
        try std.testing.expectEqual(Outcome.no_change, watch.step(.expired).end.outcome);
        _ = watch.step(sample(head, .open, &.{}, .complete));
        const first = try expectReport(watch.step(sample(head, lifecycle, &.{ run(1, .{ .completed = .success }), run(2, .{ .completed = .failure }) }, .complete)));
        _ = watch.step(.{ .reported = .deferred });
        const end = watch.step(.expired).end;
        switch (lifecycle) {
            .open => {
                try std.testing.expectEqual(Outcome.changed, end.outcome);
                try std.testing.expectEqualDeep(first, end.change.?);
                try std.testing.expectEqual(@as(usize, 1), end.undelivered_events);
            },
            .merged, .closed => {
                try std.testing.expectEqual(if (lifecycle == .merged) Outcome.merged else .closed, end.outcome);
                try std.testing.expectEqual(null, end.change);
                try std.testing.expectEqual(@as(usize, 2), end.undelivered_events);
            },
            .draft => unreachable,
        }
    }
}

test "PRW-87 expiry while a terminal report is backpressured counts only unsaved events" {
    const head: Digest = @splat(0xab);
    const runs = [_]ObservedCheck{
        run(1, .{ .completed = .success }),
        run(2, .{ .completed = .failure }),
        run(3, .{ .completed = .success }),
    };
    for ([_]Lifecycle{ .closed, .merged }) |lifecycle| {
        for (0..runs.len) |saved| {
            var watch_files: TestFiles = undefined;
            try watch_files.init();
            defer watch_files.deinit();
            var watch = Watch.init(std.testing.allocator, .loopback, 0, watch_files.history());
            defer watch.deinit();
            _ = watch.step(sample(head, .open, &.{}, .complete));
            var decision = watch.step(sample(head, lifecycle, &runs, .complete));
            for (runs[0..saved]) |check| {
                try expectCheck(decision, check, null);
                decision = watch.step(.{ .reported = .delivered });
            }
            try expectCheck(decision, runs[saved], null);
            try std.testing.expect(watch.step(.{ .reported = .deferred }) == .retry_ms);
            const end = watch.step(.expired).end;
            try std.testing.expectEqual(if (lifecycle == .closed) Outcome.closed else .merged, end.outcome);
            try std.testing.expectEqual(null, end.change);
            try std.testing.expectEqual(runs.len - saved, end.undelivered_events);
        }
    }
}

test "PRW-76 watch faults back off, recover and settle with typed outcomes" {
    var watch_files: TestFiles = undefined;
    try watch_files.init();
    defer watch_files.deinit();
    var watch = Watch.init(std.testing.allocator, .{ .budget_wait_ms = 400 }, 0, watch_files.history());
    defer watch.deinit();
    const transient: Watch.Event = .{ .failed = .{ .fault = .transient, .seen_at = 1000, .remaining_ms = 60_000 } };
    for ([_]u64{ 2000, 4000, 8000, 16_000 }) |delay| try std.testing.expectEqual(delay, watch.step(transient).wait_ms);
    const head: Digest = @splat(0xab);
    _ = watch.step(sample(head, .open, &.{}, .complete));
    var raced = sample(head, .merged, &.{}, .complete);
    raced.observed.observation.head_after = @splat(0xcd);
    try std.testing.expectEqual(@as(u64, 2000), watch.step(raced).wait_ms);
    for ([_]u64{ 4000, 8000, 16_000 }) |delay| try std.testing.expectEqual(delay, watch.step(transient).wait_ms);
    try std.testing.expectEqual(@as(u64, 400), watch.step(.{ .failed = .{ .fault = .budget_exhausted, .seen_at = 1000, .remaining_ms = 60_000 } }).wait_ms);
    try std.testing.expectEqual(Outcome.network_failure, watch.step(transient).end.outcome);

    var limited_files: TestFiles = undefined;
    try limited_files.init();
    defer limited_files.deinit();
    var limited = Watch.init(std.testing.allocator, .{}, 0, limited_files.history());
    defer limited.deinit();
    var retry: Watch.Event = .{ .failed = .{ .fault = .rate_limited, .retry_at = 1030, .seen_at = 1000, .remaining_ms = 60_000 } };
    try std.testing.expectEqual(@as(u64, 30_000), limited.step(retry).wait_ms);
    retry.failed.remaining_ms = 30_000;
    const end = limited.step(retry).end;
    try std.testing.expectEqual(Outcome.rate_limited, end.outcome);
    try std.testing.expectEqual(@as(i64, 1030), end.retry_at.?);
}

test "PRW-203 the same head reports confirmed conflict, base target and GitHub merge state independently" {
    var watch_files: TestFiles = undefined;
    try watch_files.init();
    defer watch_files.deinit();
    var watch = Watch.init(std.testing.allocator, .{}, 0, watch_files.history());
    defer watch.deinit();
    const head: Digest = @splat(1);
    var event = sample(head, .open, &.{}, .complete);
    const metadata = &event.observed.observation.metadata;
    const base: Base = .{ .repository_id = 7, .ref = @splat(2), .sha = @splat(3) };
    metadata.* = .{ .base = base, .mergeable = true, .merge_state = .blocked };
    try std.testing.expect(watch.step(event) == .wait_ms);
    metadata.base.?.sha = @splat(4);
    metadata.merge_state = .clean;
    try std.testing.expectEqualDeep(@as(@FieldType(Change, "detail"), .{ .merge_state_changed = .clean }), (try expectReport(watch.step(event))).detail);
    try std.testing.expect(watch.step(.{ .reported = .delivered }) == .wait_ms);
    metadata.mergeable = false;
    try std.testing.expectEqual(.appeared, (try expectReport(watch.step(event))).detail.conflict_changed);
    try std.testing.expect(watch.step(.{ .reported = .delivered }) == .wait_ms);
    metadata.* = .{};
    try std.testing.expect(watch.step(event) == .wait_ms);
    metadata.* = .{ .base = base, .mergeable = true, .merge_state = .clean };
    metadata.base.?.ref = @splat(5);
    const retarget = try expectReport(watch.step(event));
    try std.testing.expectEqual(head, retarget.head);
    try std.testing.expectEqual(@as(u64, 7), retarget.detail.base_retargeted.repository_id);
    try std.testing.expectEqual(metadata.base.?.ref, retarget.detail.base_retargeted.ref);
    try std.testing.expectEqual(.cleared, (try expectReport(watch.step(.{ .reported = .delivered }))).detail.conflict_changed);
    try std.testing.expect(watch.step(.{ .reported = .delivered }) == .wait_ms);
    try std.testing.expect(watch.step(event) == .wait_ms);
    metadata.base.?.repository_id = 8;
    try std.testing.expectEqual(@as(u64, 8), (try expectReport(watch.step(event))).detail.base_retargeted.repository_id);
}

test "PRW-204 complete metadata sets report individual membership changes through terminal delivery" {
    var watch_files: TestFiles = undefined;
    try watch_files.init();
    defer watch_files.deinit();
    var watch = Watch.init(std.testing.allocator, .{}, 0, watch_files.history());
    defer watch.deinit();
    var event = sample(@splat(1), .open, &.{}, .complete);
    const metadata = &event.observed.observation.metadata;
    try std.testing.expect(watch.step(event) == .wait_ms);
    metadata.* = .{ .labels = &.{ 1, 3 }, .assignees = &.{ 9, 10 } };
    try std.testing.expect(watch.step(event) == .wait_ms);
    metadata.* = .{};
    try std.testing.expect(watch.step(event) == .wait_ms);
    metadata.* = .{ .labels = &.{ 2, 3 }, .assignees = &.{ 8, 10 } };
    event.observed.observation.lifecycle = .merged;
    var decision = watch.step(event);
    const expected = [_]@FieldType(Change, "detail"){
        .{ .label_changed = .{ .id = 1, .membership = .removed } },
        .{ .label_changed = .{ .id = 2, .membership = .added } },
        .{ .assignee_changed = .{ .id = 8, .membership = .added } },
        .{ .assignee_changed = .{ .id = 9, .membership = .removed } },
    };
    const first = try expectReport(decision);
    try std.testing.expect(watch.step(.{ .reported = .deferred }) == .retry_ms);
    try std.testing.expectEqualDeep(first, try expectReport(watch.step(.retry_report)));
    for (expected) |detail| {
        try std.testing.expectEqualDeep(detail, (try expectReport(decision)).detail);
        decision = watch.step(.{ .reported = .delivered });
    }
    try std.testing.expectEqual(Outcome.merged, decision.end.outcome);
}

test "PRW-205 scalar metadata emits typed values and keeps private digests out of the payload" {
    var watch_files: TestFiles = undefined;
    try watch_files.init();
    defer watch_files.deinit();
    var watch = Watch.init(std.testing.allocator, .{}, 0, watch_files.history());
    defer watch.deinit();
    var event = sample(@splat(1), .open, &.{}, .complete);
    const metadata = &event.observed.observation.metadata;
    metadata.* = .{ .title = @splat(2), .body = @splat(3), .auto_merge = .disabled, .locked = false, .milestone = .none };
    try std.testing.expect(watch.step(event) == .wait_ms);
    metadata.* = .{ .title = @splat(4), .body = @splat(5), .auto_merge = .squash, .locked = true, .milestone = .{ .id = 10 } };
    var decision = watch.step(event);
    for ([_][]const u8{
        "\"auto_merge\":\"squash\"",
        "\"kind\":\"title_edited\"",
        "\"kind\":\"description_edited\"",
        "\"milestone_id\":10",
        "\"locked\":true",
    }) |field| {
        const change = try expectReport(decision);
        var buffer: [max_resolution_bytes]u8 = undefined;
        const payload = try encodeOutcome(&buffer, .{ .outcome = .changed, .change = change });
        try std.testing.expect(std.mem.indexOf(u8, payload, field) != null);
        const decoded = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, payload, .{});
        defer decoded.deinit();
        const fields = decoded.value.object.get("event").?.object.count();
        try std.testing.expectEqual(@as(usize, switch (change.detail) {
            .title_edited, .description_edited => 3,
            else => 4,
        }), fields);
        decision = watch.step(.{ .reported = .delivered });
    }
    try std.testing.expect(decision == .wait_ms);
    metadata.* = .{ .auto_merge = .disabled, .locked = false, .milestone = .none };
    try std.testing.expectEqual(.disabled, (try expectReport(watch.step(event))).detail.auto_merge_changed);
    try std.testing.expectEqual(Milestone.none, (try expectReport(watch.step(.{ .reported = .delivered }))).detail.milestone_changed);
    try std.testing.expectEqual(false, (try expectReport(watch.step(.{ .reported = .delivered }))).detail.conversation_lock_changed);
    try std.testing.expect(watch.step(.{ .reported = .delivered }) == .wait_ms);
}

test "PRW-207 queue transitions retain the last confirmed entry across unavailable reads" {
    var watcher_files: TestFiles = undefined;
    try watcher_files.init();
    defer watcher_files.deinit();
    var watcher = Watch.init(std.testing.allocator, .{}, 0, watcher_files.history());
    defer watcher.deinit();
    var input = sample(@splat(1), .open, &.{}, .complete);
    const metadata = &input.observed.observation.metadata;
    const first: QueueEntry = .{ .id = @splat(0x12), .state = .queued };
    const active: QueueEntry = .{ .id = first.id, .state = .awaiting_checks };
    const second: QueueEntry = .{ .id = @splat(0x34), .state = .queued };
    try std.testing.expect(watcher.step(input) == .wait_ms);
    metadata.queue = .absent;
    try std.testing.expect(watcher.step(input) == .wait_ms);
    metadata.queue = .{ .entry = first };
    const added = try expectReport(watcher.step(input));
    try std.testing.expectEqualDeep(first, added.detail.queue_entry_added);
    var buffer: [max_resolution_bytes]u8 = undefined;
    const payload = try encodeOutcome(&buffer, .{ .outcome = .changed, .change = added });
    try std.testing.expect(std.mem.endsWith(u8, payload, "\"entry_id\":\"1212121212121212121212121212121212121212121212121212121212121212\",\"state\":\"queued\"}}"));
    try std.testing.expect(watcher.step(.{ .reported = .delivered }) == .wait_ms);
    try std.testing.expect(watcher.step(input) == .wait_ms);
    metadata.queue = null;
    try std.testing.expect(watcher.step(input) == .wait_ms);
    metadata.queue = .{ .entry = active };
    try std.testing.expectEqualDeep(active, (try expectReport(watcher.step(input))).detail.queue_entry_state_changed);
    try std.testing.expect(watcher.step(.{ .reported = .delivered }) == .wait_ms);
    metadata.queue = .{ .entry = second };
    const removed = try expectReport(watcher.step(input));
    try std.testing.expectEqual(first.id, removed.detail.queue_entry_removed);
    try std.testing.expect(watcher.step(.{ .reported = .deferred }) == .retry_ms);
    try std.testing.expectEqualDeep(removed, try expectReport(watcher.step(.retry_report)));
    try std.testing.expectEqualDeep(second, (try expectReport(watcher.step(.{ .reported = .delivered }))).detail.queue_entry_added);
    try std.testing.expect(watcher.step(.{ .reported = .delivered }) == .wait_ms);
    metadata.queue = .absent;
    try std.testing.expectEqual(second.id, (try expectReport(watcher.step(input))).detail.queue_entry_removed);
    try std.testing.expect(watcher.step(.{ .reported = .delivered }) == .wait_ms);
    try std.testing.expect(watcher.step(input) == .wait_ms);
}

test "PRW-208 a REST rate hint preserves confirmed events and delays the next poll" {
    var watcher_files: TestFiles = undefined;
    try watcher_files.init();
    defer watcher_files.deinit();
    var watcher = Watch.init(std.testing.allocator, .{}, 0, watcher_files.history());
    defer watcher.deinit();
    var input = sample(@splat(1), .open, &.{}, .complete);
    input.observed.observation.metadata.mergeable = false;
    try std.testing.expect(watcher.step(input) == .wait_ms);
    input.observed.observation.metadata.mergeable = true;
    input.observed.retry_at = input.observed.seen_at + 120;
    try std.testing.expectEqual(.cleared, (try expectReport(watcher.step(input))).detail.conflict_changed);
    try std.testing.expectEqual(@as(u64, 120_000), watcher.step(.{ .reported = .delivered }).wait_ms);
    input.observed.retry_at = null;
    try std.testing.expectEqual(@as(u64, 60_000), watcher.step(input).wait_ms);
}

test "PRW-210 one bounded observation stages all metadata changes and a queue replacement" {
    comptime std.debug.assert(@sizeOf(Watch.Event) <= 1024);
    var watcher_files: TestFiles = undefined;
    try watcher_files.init();
    defer watcher_files.deinit();
    var watcher = Watch.init(std.testing.allocator, .{}, 0, watcher_files.history());
    defer watcher.deinit();
    var ids: [observation_page_size]u64 = undefined;
    for (&ids, 1..) |*id, number| id.* = number;
    var input = sample(@splat(1), .open, &.{}, .complete);
    input.observed.observation.metadata = .{
        .base = .{ .repository_id = 1, .ref = @splat(2), .sha = @splat(3) },
        .mergeable = false,
        .merge_state = .dirty,
        .auto_merge = .disabled,
        .title = @splat(4),
        .body = @splat(5),
        .milestone = .none,
        .locked = false,
        .queue = .{ .entry = .{ .id = @splat(6), .state = .queued } },
        .labels = &ids,
        .assignees = &ids,
    };
    try std.testing.expect(watcher.step(input) == .wait_ms);
    for (&ids) |*id| id.* += observation_page_size;
    input.observed.observation.metadata = .{
        .base = .{ .repository_id = 2, .ref = @splat(2), .sha = @splat(3) },
        .mergeable = true,
        .merge_state = .clean,
        .auto_merge = .squash,
        .title = @splat(7),
        .body = @splat(8),
        .milestone = .{ .id = 10 },
        .locked = true,
        .queue = .{ .entry = .{ .id = @splat(9), .state = .queued } },
        .labels = &ids,
        .assignees = &ids,
    };
    input.observed.observation.head_before = @splat(2);
    input.observed.observation.head_after = @splat(2);
    var decision = watcher.step(input);
    try std.testing.expect((try expectReport(decision)).detail == .head_changed);
    var count: usize = 0;
    while (decision == .report) : (count += 1) decision = watcher.step(.{ .reported = .delivered });
    try std.testing.expectEqual(@as(usize, 1 + 8 + 4 * observation_page_size + 2), count);
    try std.testing.expect(decision == .wait_ms);
}

test "PRW-3 inline deletion retains exact owned references until acknowledgement" {
    const allocator = std.testing.allocator;
    var state_files: TestFiles = undefined;
    try state_files.init();
    defer state_files.deinit();
    var state = Watch.init(allocator, .loopback, 0, state_files.history());
    defer state.deinit();
    const size = discussion.max_node_id_bytes;
    const raw = try allocator.alloc(u8, 4 * size);
    @memset(raw[0..size], 'i');
    @memset(raw[size..][0..size], 't');
    @memset(raw[2 * size ..][0..size], 'v');
    @memset(raw[3 * size ..][0..size], 'p');
    raw[0] = '"';
    raw[size] = '\\';
    const thread = try discussion.ThreadId.parse(raw[size..][0..size]);
    const row: discussion_compare.Record = .{ .inline_comment = .{
        .id = try discussion.InlineId.parse(raw[0..size]),
        .thread = thread,
        .review = try discussion.ReviewId.parse(raw[2 * size ..][0..size]),
        .reply_to = try discussion.InlineId.parse(raw[3 * size ..][0..size]),
        .author = null,
        .edited_at = null,
    } };
    var observed = sample(@splat(5), .open, &.{}, .complete);
    const pull = try discussion.PullId.parse("pull");
    const parent: discussion_compare.Record = .{ .thread = .{ .id = thread, .pull = pull, .resolved = false, .outdated = false, .resolved_by = null } };
    var readings = [_]discussion_compare.Sample{
        .{ .scope = .{ .thread = pull }, .visibility = 1, .coverage = .complete, .records = &.{parent} },
        .{ .scope = .{ .inline_comment = thread }, .visibility = 1, .coverage = .complete, .records = &.{row} },
    };
    observed.observed.observation.discussion_samples = &readings;
    try std.testing.expect(state.step(observed) == .wait_ms);
    readings[1].records = &.{};
    const decision = state.step(observed);
    @memset(raw, 'x');
    allocator.free(raw);
    const removed = try expectReport(decision);
    const event = removed.detail.discussion;
    try std.testing.expectEqual(.removed, event.change);
    try std.testing.expectEqualStrings(&([_]u8{'"'} ++ @as([size - 1]u8, @splat('i'))), event.subject.inline_comment.id.bytes());
    try std.testing.expectEqualStrings(&([_]u8{'\\'} ++ @as([size - 1]u8, @splat('t'))), event.subject.inline_comment.thread.bytes());
    try std.testing.expectEqualStrings(&@as([size]u8, @splat('v')), event.subject.inline_comment.review.?.bytes());
    try std.testing.expectEqualStrings(&@as([size]u8, @splat('p')), event.subject.inline_comment.reply_to.?.bytes());
    const first_buffer = try allocator.alloc(u8, max_resolution_bytes);
    defer allocator.free(first_buffer);
    const retry_buffer = try allocator.alloc(u8, max_resolution_bytes);
    defer allocator.free(retry_buffer);
    const first = try encodeOutcome(first_buffer, .{ .outcome = .changed, .change = removed });
    try std.testing.expect(state.step(.{ .reported = .deferred }) == .retry_ms);
    const retried = try expectReport(state.step(.retry_report));
    try std.testing.expectEqualStrings(first, try encodeOutcome(retry_buffer, .{ .outcome = .changed, .change = retried }));
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, first, .{});
    defer parsed.deinit();
    const details = parsed.value.object.get("event").?.object.get("details").?.object;
    try std.testing.expectEqualStrings(event.subject.inline_comment.id.bytes(), details.get("id").?.string);
    try std.testing.expectEqualStrings(event.subject.inline_comment.thread.bytes(), details.get("thread_id").?.string);
    try std.testing.expectEqualStrings(event.subject.inline_comment.review.?.bytes(), details.get("review_id").?.string);
    try std.testing.expectEqualStrings(event.subject.inline_comment.reply_to.?.bytes(), details.get("reply_to_id").?.string);
    try std.testing.expect(state.step(.{ .reported = .delivered }) == .wait_ms);
    try std.testing.expect(state.step(.retry_report) == .wait_ms);
}

test "PRW-ACTIONS superseded attempt and rerun report before a same-poll merge" {
    var watcher_files: TestFiles = undefined;
    try watcher_files.init();
    defer watcher_files.deinit();
    var watcher = Watch.init(std.testing.allocator, .loopback, 0, watcher_files.history());
    defer watcher.deinit();
    const head: Digest = @splat(0xab);
    const first: workflow_attempt.Attempt = .{ .key = .{ .run = @fromBackingInt(46859965472), .number = @fromBackingInt(1) }, .status = .in_progress, .conclusion = null };
    var initial = sample(head, .open, &.{}, .complete);
    initial.observed.observation.attempts = .{ .coverage = .complete, .current = &.{first} };
    try std.testing.expect(watcher.step(initial) == .wait_ms);
    var failed = first;
    failed.status = .completed;
    failed.conclusion = .failure;
    var passed = failed;
    passed.key.number = @fromBackingInt(2);
    passed.conclusion = .success;
    var terminal = sample(head, .merged, &.{}, .complete);
    terminal.observed.observation.attempts = .{ .coverage = .complete, .current = &.{passed}, .exact = &.{failed} };
    const failure = try expectReport(watcher.step(terminal));
    try std.testing.expectEqualDeep(failed, failure.detail.workflow_attempt_changed);
    const success = try expectReport(watcher.step(.{ .reported = .held }));
    try std.testing.expectEqualDeep(passed, success.detail.workflow_attempt_changed);
    var buf: [max_resolution_bytes]u8 = undefined;
    const text = try encodeOutcome(&buf, .{ .outcome = .changed, .change = success });
    try std.testing.expect(std.mem.endsWith(u8, text, "\"run_id\":46859965472,\"attempt\":2,\"status\":\"completed\",\"conclusion\":\"success\"}}"));
    const ending = watcher.step(.{ .reported = .held }).end;
    try std.testing.expectEqual(Outcome.merged, ending.outcome);
    try std.testing.expectEqual(null, ending.change);
}

const FailAt = struct {
    fail_index: usize,
    calls: usize = 0,

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free };

    fn allocator(self: *FailAt) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FailAt = @ptrCast(@alignCast(ptr));
        defer self.calls += 1;
        if (self.calls == self.fail_index) return null;
        return std.testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        std.testing.allocator.rawFree(memory, alignment, ret_addr);
    }
};

fn finishedRuns() [32]workflow_attempt.Attempt {
    var attempts: [32]workflow_attempt.Attempt = undefined;
    for (&attempts, 1..) |*attempt, run_id| attempt.* = .{
        .key = .{ .run = @fromBackingInt(run_id), .number = @fromBackingInt(1) },
        .status = .completed,
        .conclusion = .success,
    };
    return attempts;
}

test "PRW-ACTIONS workflow coverage is complete only for a complete, attributed sample with every allocation" {
    const head: Digest = @splat(5);
    for ([_]Coverage{ .complete, .partial }) |coverage| for ([_]bool{ false, true }) |incomplete| for ([_]usize{ std.math.maxInt(usize), 0, 1, 2 }) |fail_index| {
        var failing: FailAt = .{ .fail_index = fail_index };
        var watcher_files: TestFiles = undefined;
        try watcher_files.init();
        defer watcher_files.deinit();
        var watcher = Watch.init(std.testing.allocator, .loopback, 0, watcher_files.history());
        defer watcher.deinit();
        var observed = sample(head, .open, &.{}, .complete);
        try std.testing.expect(watcher.step(observed) == .wait_ms);
        const attempts = finishedRuns();
        observed.observed.observation.attempts = .{ .coverage = coverage, .attribution_incomplete = incomplete, .current = &attempts };
        watcher.allocator = failing.allocator();
        _ = watcher.step(observed);
        const complete = coverage == .complete and !incomplete and fail_index == std.math.maxInt(usize);
        try std.testing.expectEqual(if (complete) Coverage.complete else Coverage.partial, watcher.workflow_coverage.?);
    };
}

test "PRW-ACTIONS a failed attempt allocation stages no attempt events" {
    const head: Digest = @splat(6);
    for ([_]bool{ true, false }) |incomplete| for ([_]usize{ std.math.maxInt(usize), 0, 1 }) |fail_index| {
        var watcher_files: TestFiles = undefined;
        try watcher_files.init();
        defer watcher_files.deinit();
        var watcher = Watch.init(std.testing.allocator, .loopback, 0, watcher_files.history());
        defer watcher.deinit();
        var observed = sample(head, .open, &.{}, .complete);
        var attempts = finishedRuns();
        observed.observed.observation.attempts = .{ .coverage = .complete, .attribution_incomplete = incomplete, .current = attempts[0..1] };
        try std.testing.expect(watcher.step(observed) == .wait_ms);
        attempts[0].key.number = @fromBackingInt(2);
        observed.observed.observation.lifecycle = .draft;
        observed.observed.observation.attempts.current = &attempts;
        var failing: FailAt = .{ .fail_index = fail_index };
        watcher.allocator = failing.allocator();
        const lifecycle = try expectReport(watcher.step(observed));
        try std.testing.expectEqual(Lifecycle.draft, lifecycle.detail.lifecycle_changed);
        var decision = watcher.step(.{ .reported = .delivered });
        if (fail_index == std.math.maxInt(usize)) {
            try std.testing.expectEqual(@as(usize, 2), failing.calls);
            for (attempts) |attempt| {
                try std.testing.expectEqualDeep(attempt, (try expectReport(decision)).detail.workflow_attempt_changed);
                decision = watcher.step(.{ .reported = .delivered });
            }
        } else if (!incomplete) {
            try std.testing.expectEqual(Coverage.partial, (try expectReport(decision)).detail.workflow_coverage_changed);
            decision = watcher.step(.{ .reported = .delivered });
        }
        try std.testing.expect(decision == .wait_ms);
    };
}

test "PRW-ACTIONS coverage changes report once on the same head without changing lifecycle outcomes" {
    var watcher_files: TestFiles = undefined;
    try watcher_files.init();
    defer watcher_files.deinit();
    var watcher = Watch.init(std.testing.allocator, .loopback, 0, watcher_files.history());
    defer watcher.deinit();
    const head: Digest = @splat(1);
    var covered = sample(head, .open, &.{}, .complete);
    covered.observed.observation.attempts.coverage = .complete;
    const incomplete = sample(head, .open, &.{}, .complete);
    try std.testing.expect(watcher.step(covered) == .wait_ms);
    const lost = try expectReport(watcher.step(incomplete));
    try std.testing.expectEqual(.partial, lost.detail.workflow_coverage_changed);
    var buf: [max_resolution_bytes]u8 = undefined;
    const text = try encodeOutcome(&buf, .{ .outcome = .changed, .change = lost });
    try std.testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"workflow_coverage_changed\"") != null);
    try std.testing.expect(std.mem.endsWith(u8, text, "\"coverage\":\"partial\"}}"));
    try std.testing.expect(watcher.step(.{ .reported = .delivered }) == .wait_ms);
    try std.testing.expect(watcher.step(incomplete) == .wait_ms);
    const restored = try expectReport(watcher.step(covered));
    try std.testing.expectEqual(.complete, restored.detail.workflow_coverage_changed);
    try std.testing.expect(watcher.step(.{ .reported = .delivered }) == .wait_ms);
    const hidden_head: Digest = @splat(9);
    var recovering_files: TestFiles = undefined;
    try recovering_files.init();
    defer recovering_files.deinit();
    var recovering = Watch.init(std.testing.allocator, .loopback, 0, recovering_files.history());
    defer recovering.deinit();
    try std.testing.expect(recovering.step(sample(hidden_head, .open, &.{}, .complete)) == .wait_ms);
    const finished: workflow_attempt.Attempt = .{
        .key = .{ .run = @fromBackingInt(46859965472), .number = @fromBackingInt(2) },
        .status = .completed,
        .conclusion = .success,
    };
    var proof_gap = sample(hidden_head, .open, &.{}, .complete);
    proof_gap.observed.observation.attempts = .{ .coverage = .complete, .attribution_incomplete = true, .current = &.{finished} };
    const visible = try expectReport(recovering.step(proof_gap));
    try std.testing.expectEqualDeep(finished, visible.detail.workflow_attempt_changed);
    try std.testing.expect(recovering.step(.{ .reported = .delivered }) == .wait_ms);
    proof_gap.observed.observation.attempts.attribution_incomplete = false;
    try std.testing.expectEqual(.complete, (try expectReport(recovering.step(proof_gap))).detail.workflow_coverage_changed);
    try std.testing.expect(recovering.step(.{ .reported = .delivered }) == .wait_ms);
    try std.testing.expect(recovering.step(proof_gap) == .wait_ms);
    const new_head: Digest = @splat(2);
    const changed = try expectReport(watcher.step(sample(new_head, .open, &.{}, .complete)));
    try std.testing.expect(changed.detail == .head_changed);
    try std.testing.expect(watcher.step(.{ .reported = .delivered }) == .wait_ms);
    var terminal = sample(new_head, .merged, &.{}, .complete);
    terminal.observed.observation.attempts.coverage = .complete;
    try std.testing.expectEqual(Outcome.merged, watcher.step(terminal).end.outcome);
}
