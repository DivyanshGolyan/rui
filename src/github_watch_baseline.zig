const std = @import("std");
const pr = @import("github_pr_watch.zig");
const discussion = @import("github_discussion.zig");
const compare = @import("github_discussion_compare.zig");
const Watch = pr.Watch;
const TestFiles = @import("github_watch_history.zig").TestFiles;
const Writer = std.Io.Writer;
const Reader = std.Io.Reader;
const magic = "RUIW\x01";

const codec = @import("github_watch_codec.zig");
const Decoder = codec.Decoder;

pub fn save(watch: *Watch, w: *Writer) !void {
    try w.writeAll(magic);
    try watch.writeCheckpoint(codec.Encoder{ .writer = w });
}

pub fn load(watch: *Watch, r: *Reader) !void {
    var d: Decoder = .{ .r = r };
    if (!std.mem.eql(u8, &(try d.read([magic.len]u8)), magic)) return error.InvalidBaseline;
    try watch.readCheckpoint(&d);
}

test "watch baseline restores typed rows, omitted scope coverage and initialized prefixes" {
    const a = std.testing.allocator;
    var files: TestFiles = undefined;
    try files.init();
    defer files.deinit();
    var old = Watch.init(a, .{}, 1, files.history());
    defer old.deinit();
    old.pull = .{ .head = @splat(0x13), .lifecycle = .draft };
    old.reviews = .approved;
    old.metadata.labels = &.{ 19, 27 };
    old.metadata.queue = .{ .entry = .{ .id = @splat(0x22), .state = .locked } };
    old.statuses_seeded = true;
    old.attempt_tracker = try a.create(pr.AttemptTracker);
    const tracker = old.attempt_tracker.?;
    tracker.seedHead(old.pull.?.head);
    tracker.len = 1;
    tracker.entries[0] = .{ .key = .{ .run = @fromBackingInt(129), .number = @fromBackingInt(2) }, .status = .in_progress, .conclusion = null };
    old.workflow_coverage = .partial;
    old.discussion_state = try compare.State.init(a, 8, 16, 1024);
    const state = &old.discussion_state.?;
    const pull = try discussion.PullId.parse("P1");
    try state.bind(pull);
    const row: compare.Record = .{ .conversation = .{ .id = try discussion.ConversationId.parse("C3"), .pull = pull, .author = null, .edited_at = null } };
    const sample: compare.Sample = .{ .scope = .{ .conversation = pull }, .visibility = 324, .coverage = .complete, .records = &.{row} };
    var events: [2]compare.Event = undefined;
    var pending: discussion.IdBytes = .{ .buffer = null };
    _ = try state.observe(sample, &events, &pending);
    state.omit(&.{});
    var bytes: [1024]u8 = undefined;
    var writer: Writer = .fixed(&bytes);
    try save(&old, &writer);
    var restored = Watch.init(a, .{}, 99, files.history());
    defer restored.deinit();
    var reader: Reader = .fixed(writer.buffered());
    try load(&restored, &reader);
    try std.testing.expectEqualDeep(old.pull, restored.pull);
    try std.testing.expectEqual(old.reviews, restored.reviews);
    try std.testing.expectEqualDeep(old.metadata, restored.metadata);
    try std.testing.expectEqual(old.workflow_coverage, restored.workflow_coverage);
    try std.testing.expectEqualDeep(tracker.entries[0], restored.attempt_tracker.?.entries[0]);
    try std.testing.expect(restored.statuses_seeded and !restored.runs_seeded);
    var empty = sample;
    empty.records = &.{};
    try std.testing.expectEqual(0, (try restored.discussion_state.?.observe(empty, &events, &pending)).len);
    for (0..writer.buffered().len) |n| {
        var truncated: Reader = .fixed(writer.buffered()[0..n]);
        var partial = Watch.init(a, .{}, 0, files.history());
        defer partial.deinit();
        try std.testing.expectError(error.EndOfStream, load(&partial, &truncated));
    }
}

const workflow_poll = @import("github_workflow_poll.zig");

pub fn saveWorkflow(state: *const workflow_poll.State, w: *Writer) !void {
    try state.writeCheckpoint(codec.Encoder{ .writer = w });
}

pub fn loadWorkflow(state: *workflow_poll.State, r: *Reader) !void {
    var d: Decoder = .{ .r = r };
    try state.readCheckpoint(&d);
}

test "watch baseline restores independent discussion coverage for removal" {
    const a = std.testing.allocator;
    var files: TestFiles = undefined;
    try files.init();
    defer files.deinit();
    var initial = Watch.init(a, .{}, 1, files.history());
    defer initial.deinit();
    initial.discussion_state = try compare.State.init(a, 8, 16, 1024);
    const state = &initial.discussion_state.?;
    const pull = try discussion.PullId.parse("P5");
    const request: compare.Record = .{ .review_request = .{ .id = try @FieldType(discussion.ReviewRequest, "id").parse("RR"), .pull = pull, .reviewer = null } };
    const comment: compare.Record = .{ .conversation = .{ .id = try discussion.ConversationId.parse("C5"), .pull = pull, .author = null, .edited_at = null } };
    var comments: compare.Sample = .{ .scope = .{ .conversation = pull }, .visibility = 1, .coverage = .partial, .records = &.{comment} };
    var requests: compare.Sample = .{ .scope = .{ .review_request = pull }, .visibility = 2, .coverage = .complete, .records = &.{request} };
    var events: [2]compare.Event = undefined;
    var ids: [128]u8 = undefined;
    var pending: discussion.IdBytes = .{ .buffer = &ids };
    _ = try state.observe(comments, &events, &pending);
    _ = try state.observe(requests, &events, &pending);
    state.omit(&.{requests});
    var bytes: [256]u8 = undefined;
    var writer: Writer = .fixed(&bytes);
    try save(&initial, &writer);
    var restored = Watch.init(a, .{}, 0, files.history());
    defer restored.deinit();
    var reader: Reader = .fixed(writer.buffered());
    try load(&restored, &reader);
    comments.coverage = .complete;
    comments.records = &.{};
    requests.records = &.{};
    const dst = &restored.discussion_state.?;
    try std.testing.expectEqual(0, (try dst.observe(comments, &events, &pending)).len);
    const removed = try dst.observe(requests, &events, &pending);
    try std.testing.expectEqual(1, removed.len);
    try std.testing.expectEqual(.removed, removed[0].change);
    try std.testing.expectEqualStrings("RR", removed[0].subject.review_request.id.bytes());
}

test "watch baseline restores transitions against independent disk histories" {
    const Pool = @import("github_watch_file.zig").Pool;
    const History = @import("github_watch_history.zig").History;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var usage = std.atomic.Value(u64).init(0);
    const budget: @import("ScratchBudget.zig") = .{ .used = &usage, .limit = 128 * 1024 };
    var pool = try Pool.open(std.testing.io, tmp.dir, 13, budget);
    defer pool.deinit();
    const runs = pool.file(.runs);
    const statuses = pool.file(.statuses);
    var checks = [_]pr.ObservedCheck{
        .{ .id = 17, .data = .{ .check_run = .queued } },
        .{ .id = 11, .data = .{ .commit_status = .{ .created_at = 9, .context = @splat(0x8a), .state = .pending } } },
    };
    const event: Watch.Event = .{ .observed = .{ .seen_at = 1000, .remaining_ms = 60_000, .observation = .{ .observed_at = 10, .head_before = @splat(3), .head_after = @splat(3), .lifecycle = .open, .checks = &checks, .runs_coverage = .complete, .statuses_coverage = .complete, .reviews = &.{}, .reviews_coverage = .complete, .review_requested = false } } };
    var bytes: [128]u8 = undefined;
    var writer: Writer = .fixed(&bytes);
    {
        var history = History.init(runs, statuses);
        var initial = Watch.init(a, .{}, 7, .of(&history));
        defer initial.deinit();
        try std.testing.expect(initial.step(event) == .wait_ms);
        try save(&initial, &writer);
    }
    var history = History.init(runs, statuses);
    var restored = Watch.init(a, .{}, 8, .of(&history));
    defer restored.deinit();
    var reader: Reader = .fixed(writer.buffered());
    try load(&restored, &reader);
    try std.testing.expect(restored.step(event) == .wait_ms);
    checks[0].data.check_run = .{ .completed = .success };
    checks[1].id = 14;
    checks[1].data.commit_status.state = .failure;
    const run = restored.step(event).report.detail.check_changed;
    try std.testing.expectEqual(17, run.check.id);
    try std.testing.expectEqual(pr.RunState.queued, run.previous.?.check_run);
    try std.testing.expectEqual(.success, run.check.state.check_run.completed);
    const status = restored.step(.{ .reported = .delivered }).report.detail.check_changed;
    try std.testing.expectEqual(14, status.check.id);
    try std.testing.expectEqual(.pending, status.previous.?.commit_status);
    try std.testing.expectEqual(.failure, status.check.state.commit_status);
    try std.testing.expect(restored.step(.{ .reported = .delivered }) == .wait_ms);
}
