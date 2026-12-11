const std = @import("std");
const TestFiles = @import("github_watch_history.zig").TestFiles;
const watch = @import("github_pr_watch.zig");

pub fn readEvent(reader: *std.Io.Reader, buffer: []u8) ![]const u8 {
    var prefix: [2]u8 = undefined;
    try reader.readSliceAll(&prefix);
    const size = std.mem.readInt(u16, &prefix, .little);
    if (size == 0 or size > watch.max_event_bytes or size > buffer.len) return error.InvalidRecord;
    const event = buffer[0..size];
    try reader.readSliceAll(event);
    return event;
}

fn observation(head: watch.Digest, lifecycle: watch.Lifecycle, checks: []const watch.ObservedCheck) watch.Observation {
    return .{
        .observed_at = 7,
        .head_before = head,
        .head_after = head,
        .lifecycle = lifecycle,
        .checks = checks,
        .runs_coverage = .complete,
        .statuses_coverage = .complete,
        .reviews = &.{},
        .reviews_coverage = .complete,
        .review_requested = false,
    };
}

fn check(state: watch.RunState) watch.ObservedCheck {
    return .{ .id = 1, .data = .{ .check_run = state } };
}

test "streamed PR watch delivery preserves typed event order after comparison is freed" {
    const baseline = observation(@splat(1), .open, &.{check(.pending)});
    const merged = observation(@splat(2), .merged, &.{check(.{ .completed = .success })});
    var queue: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&queue);
    const count = blk: {
        var state_files: TestFiles = undefined;
        try state_files.init();
        defer state_files.deinit();
        var state = watch.Watch.init(std.testing.allocator, .loopback, 0, state_files.history());
        defer state.deinit();
        var count: usize = undefined;
        try state.stageObservation(baseline, &writer, &count);
        try std.testing.expectEqual(0, count);
        try state.stageObservation(merged, &writer, &count);
        try std.testing.expectEqual(0, state.staged.len);
        break :blk count;
    };
    try std.testing.expectEqual(2, count);

    var expected_files: TestFiles = undefined;
    try expected_files.init();
    defer expected_files.deinit();
    var expected = watch.Watch.init(std.testing.allocator, .loopback, 0, expected_files.history());
    defer expected.deinit();
    _ = expected.step(.{ .observed = .{ .observation = baseline, .seen_at = 0, .remaining_ms = 1000 } });
    var typed = expected.step(.{ .observed = .{ .observation = merged, .seen_at = 0, .remaining_ms = 1000 } });
    var schedule: watch.Schedule = .init(.loopback, 0);
    var decision = schedule.observed(.merged, null, 0, count);
    var reader: std.Io.Reader = .fixed(writer.buffered());
    var event_buffer: [watch.max_event_bytes]u8 = undefined;
    var typed_buffer: [watch.max_resolution_bytes]u8 = undefined;
    var streamed_buffer: [watch.max_resolution_bytes]u8 = undefined;
    for (0..count) |index| {
        try std.testing.expect(decision == .report);
        const event = try readEvent(&reader, &event_buffer);
        try std.testing.expectEqual(schedule.pacing.second_ms, schedule.step(.{ .reported = .deferred }).retry_ms);
        try std.testing.expect(schedule.step(.retry_report) == .report);
        try std.testing.expectEqual(count - index, schedule.step(.expired).end.undelivered_events);
        try std.testing.expectEqualStrings(
            try watch.encodeOutcome(&typed_buffer, .{ .outcome = .changed, .change = typed.report }),
            try watch.encodeDelivery(&streamed_buffer, .{ .outcome = .changed }, event),
        );
        const report: watch.Watch.Report = if (index == 0) .delivered else .held;
        decision = schedule.step(.{ .reported = report });
        typed = expected.step(.{ .reported = report });
    }
    try std.testing.expectEqualDeep(typed.end, decision.end);
    try std.testing.expectError(error.EndOfStream, readEvent(&reader, &event_buffer));
}

test "streamed PR watch drains the committed prefix after an incomplete queue write" {
    var state_files: TestFiles = undefined;
    try state_files.init();
    defer state_files.deinit();
    var state = watch.Watch.init(std.testing.allocator, .loopback, 0, state_files.history());
    defer state.deinit();
    var queue: [192]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&queue);
    const baseline = observation(@splat(1), .open, &.{check(.pending)});
    const changed = observation(@splat(2), .open, &.{check(.{ .completed = .success })});
    var count: usize = undefined;
    try state.stageObservation(baseline, &writer, &count);
    try std.testing.expectEqual(0, count);
    try std.testing.expectError(error.WriteFailed, state.stageObservation(changed, &writer, &count));
    try std.testing.expectEqual(1, count);

    var schedule: watch.Schedule = .init(.loopback, 0);
    try std.testing.expect(schedule.exhausted(count) == .report);
    var reader: std.Io.Reader = .fixed(writer.buffered());
    var event_buffer: [watch.max_event_bytes]u8 = undefined;
    const event = try readEvent(&reader, &event_buffer);
    try std.testing.expect(std.mem.find(u8, event, "head_changed") != null);
    try std.testing.expectEqual(schedule.pacing.second_ms, schedule.step(.{ .reported = .deferred }).retry_ms);
    try std.testing.expectEqualDeep(watch.Watch.End{
        .outcome = .resource_exhausted,
        .undelivered_events = 1,
    }, schedule.step(.expired).end);
    try std.testing.expect(schedule.step(.retry_report) == .report);
    try std.testing.expectEqualDeep(watch.Watch.End{ .outcome = .resource_exhausted }, schedule.step(.{ .reported = .held }).end);
    try std.testing.expectError(error.EndOfStream, readEvent(&reader, &event_buffer));
}

test "streamed PR watch drains events before reporting checkpoint exhaustion" {
    var schedule: watch.Schedule = .init(.loopback, 0);
    try std.testing.expect(schedule.observed(.merged, null, 0, 2) == .report);
    try std.testing.expect(schedule.exhausted(2) == .report);
    try std.testing.expect(schedule.step(.{ .reported = .delivered }) == .report);
    try std.testing.expectEqualDeep(watch.Watch.End{
        .outcome = .resource_exhausted,
        .undelivered_events = 1,
    }, schedule.step(.expired).end);
    try std.testing.expectEqualDeep(watch.Watch.End{ .outcome = .resource_exhausted }, schedule.step(.{ .reported = .delivered }).end);
}
