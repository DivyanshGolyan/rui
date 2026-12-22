const backing = @import("github_checkpoint.zig");
const std = @import("std");
const catalog = @import("github_catalog.zig");
const Target = @import("github_target.zig").Target;
const Subscription = @import("github_selector.zig").Subscription;
const sample = @import("github_sample.zig");
const Observation = sample.Observation;
const Schedule = @import("github_polling.zig").Schedule;
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Budget = @import("github_client.zig").Budget;

pub const Checkpoint = struct {
    pub fn active(self: Checkpoint) bool {
        return running(self.rows) or running(self.runs orelse &.{});
    }

    rows: []const Observation,
    runs: ?[]const Observation,
    workflow_state: ?@import("github_workflow_poll.zig").Checkpoint = null,
};

pub const Source = struct {
    name: Text,
    schedule: Schedule = .{},
    checkpoint: ?usize = null,

    pub fn budget(self: Source, target: catalog.Target) Budget {
        if (target == .discussion) return .graphql;
        if (std.mem.eql(u8, self.name, "pull_request_review_thread")) return if (target == .review_comment) .both else .graphql;
        if (std.mem.eql(u8, self.name, "merge_queue")) return .both;
        return .rest;
    }

    pub fn previous(self: *const Source, arena: Allocator, history: *backing.Storage) !?Checkpoint {
        const index = self.checkpoint orelse return null;
        var reader = std.json.Reader.init(arena, try history.reader(index));
        defer reader.deinit();
        return try std.json.parseFromTokenSourceLeaky(Checkpoint, arena, &reader, .{ .allocate = .alloc_always });
    }

    pub fn save(self: *Source, history: *backing.Storage, index: usize, current: Checkpoint) !void {
        try history.begin(index);
        try std.json.Stringify.value(current, .{}, history.writer());
        try self.commit(history, index);
    }

    pub fn commit(self: *Source, history: *backing.Storage, index: usize) !void {
        try history.commit(index);
        self.checkpoint = index;
    }
};

fn essential(target: catalog.Target, name: Text) bool {
    const event: Text = switch (target) {
        .repository, .workflow, .commit => return false,
        .pull_request => "pull_request",
        .discussion => "discussion",
        .issue => "issues",
        .comment => "issue_comment",
        .review_comment => "pull_request_review_comment",
        .workflow_run => "workflow_run",
        .check_run => "check_run",
        .job => "workflow_job",
        .branch => "push",
    };
    return std.mem.eql(u8, name, event);
}

pub fn plan(arena: Allocator, target: catalog.Target, sub: Subscription) ![]Source {
    var sources: std.ArrayList(Source) = .empty;
    for (catalog.events(target)) |name| {
        if (!essential(target, name) and !sub.observes(name)) continue;
        try sources.append(arena, .{ .name = name });
    }
    if (target == .pull_request and sub.observes("pull_request")) try sources.append(arena, .{ .name = "merge_queue" });
    return sources.items;
}

const ci = @import("github_ci.zig");

pub fn observe(arena: Allocator, client: anytype, target: Target, event: Text, prior: ?Checkpoint) !Checkpoint {
    var progress: ci.Progress = .{ .workflow_state = if (prior) |p| p.workflow_state else null };
    const rows = try collect(arena, client, target, event, if (prior) |p| p.rows else null, if (prior) |p| p.runs else null, &progress);
    return .{ .rows = rows, .runs = progress.runs, .workflow_state = progress.workflow_state };
}

fn collect(arena: Allocator, client: anytype, target: Target, event: Text, previous: ?[]const Observation, previous_runs: ?[]const Observation, progress: *ci.Progress) ![]const Observation {
    const jobs = std.mem.eql(u8, event, "workflow_job");
    switch (target.subject) {
        .discussion => return @import("github_forum.zig").observe(arena, client, target),
        .workflow, .workflow_run, .job, .check_run => return ci.observe(arena, client, target, jobs, if (jobs) previous_runs else previous, progress),
        .pull_request, .commit => {
            if (std.mem.eql(u8, event, "merge_queue")) return @import("github_pull.zig").queue(arena, client, target, previous);
            for ([_]Text{ "check_run", "status", "workflow_run", "workflow_job" }) |name| {
                if (std.mem.eql(u8, event, name)) return ci.observeScoped(arena, client, target, event, if (jobs) previous_runs else previous, progress);
            }
            for ([_]Text{ "pull_request", "pull_request_review", "pull_request_review_thread", "commit_comment" }) |name| {
                if (std.mem.eql(u8, event, name)) return @import("github_pull.zig").observe(arena, client, target, event, previous);
            }
        },
        else => {},
    }
    return @import("github_social.zig").observe(arena, client, target, event, previous);
}

fn running(rows: []const Observation) bool {
    for (rows) |row| {
        const event = row.payload.object.get("event").?.string;
        if (std.mem.eql(u8, event, "status")) {
            if (row.payload.object.get("state")) |state| if (std.mem.eql(u8, state.string, "pending")) return true;
        } else if (row.payload.object.get(event)) |entity| {
            if (entity != .object) continue;
            if (entity.object.get("status")) |status| {
                if (status == .string and !std.mem.eql(u8, status.string, "completed")) return true;
            }
        }
    }
    return false;
}

test "GitHub checks only still observe the PR lifecycle and until reviews" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"only":["check_run"],"until":["pull_request_review"]}
    , .{});
    const sub = (try @import("github_selector.zig").parse(arena, args, .pull_request)).ok;
    const sources = try plan(arena, .pull_request, sub);
    try std.testing.expectEqual(3, sources.len);
    try std.testing.expectEqualStrings("pull_request", sources[0].name);
    try std.testing.expectEqualStrings("pull_request_review", sources[1].name);
    try std.testing.expectEqualStrings("check_run", sources[2].name);
}

test "GitHub source restores the last good job and workflow snapshots together" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    var jobs = Source{ .name = "workflow_job" };
    var fixture: backing.TestPool = undefined;
    const pool = try fixture.open();
    defer fixture.deinit();
    var history = backing.Storage.init(pool);
    try std.testing.expect(try jobs.previous(arena, &history) == null);
    const row: Observation = .{ .identity = "workflow_run/17/2", .payload = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"event":"workflow_run","workflow_run":{"status":"in_progress"}}
    , .{}) };
    try jobs.save(&history, 0, .{ .rows = &.{}, .runs = &.{row} });
    _ = jobs.schedule.fail(0, error.HttpFailure, null, 0);
    const restored = (try jobs.previous(arena, &history)).?;
    try std.testing.expectEqual(0, restored.rows.len);
    try std.testing.expectEqualStrings("workflow_run/17/2", restored.runs.?[0].identity);
    try std.testing.expect(running(restored.runs.?));
}

test "GitHub jobs-only selection ends with a direct run but follows future workflow runs" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const args = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"only":["workflow_job"]}
    , .{});
    const selector = @import("github_selector.zig");
    const direct = (try selector.parse(arena, args, .workflow_run)).ok;
    const run = try plan(arena, .workflow_run, direct);
    try std.testing.expectEqual(2, run.len);
    try std.testing.expectEqualStrings("workflow_run", run[0].name);
    try std.testing.expectEqualStrings("workflow_job", run[1].name);
    const ended: Observation = .{ .identity = "workflow_run/17/1", .terminal = true, .payload = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"event":"workflow_run","action":"completed","workflow_run":{"status":"completed","conclusion":"success"}}
    , .{}) };
    try std.testing.expect(!direct.selected(ended.payload));
    const result = try sample.compare(arena, direct, null, &.{ended});
    try std.testing.expectEqual(1, result.deliveries.items.len);
    try std.testing.expect(result.deliveries.items[0].end == .target_terminal);
    const workflow = try plan(arena, .workflow, (try selector.parse(arena, args, .workflow)).ok);
    try std.testing.expectEqual(1, workflow.len);
    try std.testing.expectEqualStrings("workflow_job", workflow[0].name);
}

test "GitHub workflow source preserves attribution across an empty run or job sample" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const identity: @import("github_workflow_attempt.zig").Identity = .{
        .run = @fromBackingInt(37),
        .digest = @splat(7),
        .provenance = .revoked,
    };
    for ([_]Text{ "workflow_run", "workflow_job" }) |name| {
        var source = Source{ .name = name };
        var fixture: backing.TestPool = undefined;
        const pool = try fixture.open();
        defer fixture.deinit();
        var history = backing.Storage.init(pool);
        try source.save(&history, 0, .{
            .rows = &.{},
            .runs = if (std.mem.eql(u8, name, "workflow_job")) &.{} else null,
            .workflow_state = .{ .head = @as(@import("github_workflow_attempt.zig").Digest, @splat(1)), .rotation = 2, .confirmed = &.{identity} },
        });
        const saved = (try source.previous(arena, &history)).?;
        try std.testing.expectEqual(0, saved.rows.len);
        try std.testing.expectEqual(2, saved.workflow_state.?.rotation);
        try std.testing.expect(std.meta.eql(identity, saved.workflow_state.?.confirmed[0]));
    }
}

test "GitHub job cadence includes parent runs even without active jobs" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const job: Observation = .{ .identity = "job", .payload = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"event":"workflow_job","workflow_job":{"status":"completed"}}
    , .{}) };
    for ([_][]const Observation{ &.{}, &.{job} }) |jobs| {
        for ([_]bool{ false, true }) |active| {
            const run: Observation = .{ .identity = "run", .payload = try std.json.parseFromSliceLeaky(std.json.Value, arena, if (active)
                \\{"event":"workflow_run","workflow_run":{"status":"in_progress"}}
            else
                \\{"event":"workflow_run","workflow_run":{"status":"completed"}}
            , .{}) };
            const saved: Checkpoint = .{ .rows = jobs, .runs = &.{run} };
            try std.testing.expectEqual(active, saved.active());
        }
    }
}

test "GitHub source budgets account for target-specific lookups" {
    const Case = struct { catalog.Target, Text, Budget };
    for ([_]Case{
        .{ .discussion, "discussion", .graphql },
        .{ .discussion, "discussion_comment", .graphql },
        .{ .pull_request, "pull_request_review_thread", .graphql },
        .{ .review_comment, "pull_request_review_thread", .both },
        .{ .pull_request, "merge_queue", .both },
        .{ .pull_request, "pull_request", .rest },
        .{ .pull_request, "pull_request_review", .rest },
        .{ .review_comment, "pull_request_review_comment", .rest },
        .{ .issue, "issue_comment", .rest },
        .{ .pull_request, "workflow_run", .rest },
        .{ .pull_request, "workflow_job", .rest },
        .{ .commit, "workflow_run", .rest },
        .{ .workflow_run, "workflow_job", .rest },
        .{ .pull_request, "check_run", .rest },
        .{ .pull_request, "status", .rest },
    }) |case| {
        const source: Source = .{ .name = case[1] };
        try std.testing.expectEqual(case[2], source.budget(case[0]));
    }
}
