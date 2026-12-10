const std = @import("std");

pub const default_waits_ms = Waits{ 2_000, 4_000, 8_000 };
pub const Waits = [3]u64;
pub const maximum_attempts: u64 = default_waits_ms.len + 1;

pub const Input = struct {
    waits_ms: Waits,
    retry_after_ms: ?u64 = null,
    retry_after_deadline_ms: ?i64 = null,
};

pub fn isFinal(attempt_ordinal: u64) bool {
    return attempt_ordinal >= maximum_attempts;
}

pub fn validateWaits(waits_ms: Waits, now_ms: i64) error{InvalidRetryWait}!void {
    for (waits_ms) |wait_ms| {
        if (wait_ms == 0 or wait_ms > std.math.maxInt(i64)) return error.InvalidRetryWait;
        _ = std.math.add(i64, now_ms, @intCast(wait_ms)) catch return error.InvalidRetryWait;
    }
}

pub fn check(attempt_ordinal: u64, input: Input) error{ InvalidAttemptOrdinal, InvalidRetryWait }!void {
    if (attempt_ordinal == 0 or attempt_ordinal > maximum_attempts) {
        return error.InvalidAttemptOrdinal;
    }
    for (input.waits_ms) |wait_ms| {
        if (wait_ms == 0 or wait_ms > std.math.maxInt(i64)) return error.InvalidRetryWait;
    }
    if (input.retry_after_ms) |retry_after_ms| {
        if (retry_after_ms > std.math.maxInt(i64)) return error.InvalidRetryWait;
    }
}

pub fn dueAt(attempt_ordinal: u64, input: Input, now_ms: i64, random: u64) error{ InvalidAttemptOrdinal, InvalidRetryWait, Overflow }!i64 {
    try check(attempt_ordinal, input);
    if (isFinal(attempt_ordinal)) return error.InvalidAttemptOrdinal;
    const index: usize = @intCast(attempt_ordinal - 1);
    var due_at_ms = try std.math.add(i64, now_ms, @intCast(input.waits_ms[index]));
    if (input.retry_after_ms) |delay_ms| {
        const provider_due = std.math.add(i64, now_ms, @intCast(delay_ms)) catch due_at_ms;
        due_at_ms = @max(due_at_ms, provider_due);
    }
    due_at_ms = @max(due_at_ms, input.retry_after_deadline_ms orelse 0);
    const jitter_ms: i64 = @intCast(1 + random % @max(1, input.waits_ms[index] / 4));
    return due_at_ms +| jitter_ms;
}

pub fn restUntil(input: Input, now_ms: i64) i64 {
    const wait_ms = @max(input.retry_after_ms orelse 0, input.waits_ms[0]);
    return @max(now_ms +| @as(i64, @intCast(@min(wait_ms, std.math.maxInt(i64)))), input.retry_after_deadline_ms orelse 0);
}

test "a rate-limited connection rests until the later of its first retry wait, the provider's Retry-After and the provider's deadline" {
    const max = std.math.maxInt(i64);
    const huge: u64 = @as(u64, @intCast(max)) + 1;
    const Row = struct { input: Input, now_ms: i64, want: i64 };
    for ([_]Row{
        .{ .input = .{ .waits_ms = default_waits_ms }, .now_ms = 1_000, .want = 3_000 },
        .{ .input = .{ .waits_ms = default_waits_ms, .retry_after_ms = 500 }, .now_ms = 1_000, .want = 3_000 },
        .{ .input = .{ .waits_ms = default_waits_ms, .retry_after_ms = 2_000 }, .now_ms = 1_000, .want = 3_000 },
        .{ .input = .{ .waits_ms = default_waits_ms, .retry_after_ms = 9_000 }, .now_ms = 1_000, .want = 10_000 },
        .{ .input = .{ .waits_ms = default_waits_ms, .retry_after_deadline_ms = 2_999 }, .now_ms = 1_000, .want = 3_000 },
        .{ .input = .{ .waits_ms = default_waits_ms, .retry_after_deadline_ms = 20_000 }, .now_ms = 1_000, .want = 20_000 },
        .{ .input = .{ .waits_ms = default_waits_ms, .retry_after_ms = 9_000, .retry_after_deadline_ms = 20_000 }, .now_ms = 1_000, .want = 20_000 },
        .{ .input = .{ .waits_ms = default_waits_ms, .retry_after_ms = 30_000, .retry_after_deadline_ms = 20_000 }, .now_ms = 1_000, .want = 31_000 },
        .{ .input = .{ .waits_ms = default_waits_ms, .retry_after_deadline_ms = -5 }, .now_ms = -10_000, .want = -5 },
        .{ .input = .{ .waits_ms = default_waits_ms }, .now_ms = -10_000, .want = 0 },
        .{ .input = .{ .waits_ms = .{ huge, 4_000, 8_000 } }, .now_ms = 1_000, .want = max },
        .{ .input = .{ .waits_ms = default_waits_ms, .retry_after_ms = huge }, .now_ms = 0, .want = max },
        .{ .input = .{ .waits_ms = default_waits_ms }, .now_ms = max - 1, .want = max },
    }) |row| try std.testing.expectEqual(row.want, restUntil(row.input, row.now_ms));
}

test "a retry is due after its configured wait or Retry-After, and the final attempt has no next one" {
    const defaults = Input{ .waits_ms = default_waits_ms };
    try std.testing.expectEqual(@as(i64, 2_001), try dueAt(1, defaults, 0, 0));
    try std.testing.expectEqual(@as(i64, 4_001), try dueAt(2, defaults, 0, 0));
    try std.testing.expectEqual(@as(i64, 8_001), try dueAt(3, defaults, 0, 0));
    try std.testing.expectError(error.InvalidAttemptOrdinal, dueAt(4, defaults, 0, 0));

    try std.testing.expectEqual(@as(i64, 6_001), try dueAt(2, .{
        .waits_ms = defaults.waits_ms,
        .retry_after_ms = 6_000,
    }, 0, 0));
    try std.testing.expectEqual(@as(i64, 8_001), try dueAt(3, .{
        .waits_ms = defaults.waits_ms,
        .retry_after_ms = 6_000,
    }, 0, 0));

    try std.testing.expectError(error.InvalidAttemptOrdinal, dueAt(0, defaults, 0, 0));
    try std.testing.expectError(error.InvalidAttemptOrdinal, dueAt(5, defaults, 0, 0));
    try std.testing.expectError(error.InvalidRetryWait, dueAt(1, .{
        .waits_ms = .{ 0, 4_000, 8_000 },
    }, 0, 0));
    try std.testing.expectError(error.InvalidRetryWait, dueAt(1, .{
        .waits_ms = .{ @as(u64, @intCast(std.math.maxInt(i64))) + 1, 4_000, 8_000 },
    }, 0, 0));
    try std.testing.expectError(error.InvalidRetryWait, dueAt(1, .{
        .waits_ms = defaults.waits_ms,
        .retry_after_ms = @as(u64, @intCast(std.math.maxInt(i64))) + 1,
    }, 0, 0));
}

test "retry dates stay absolute across body transfer and checked settlement arithmetic" {
    const now_ms: i64 = 1_700_000_015_000;
    const waits = default_waits_ms;
    for ([_]i64{ now_ms - 5_000, now_ms, now_ms + 1_000 }) |deadline| {
        try std.testing.expectEqual(@as(i64, now_ms + 2_001), try dueAt(1, .{
            .waits_ms = waits,
            .retry_after_deadline_ms = deadline,
        }, now_ms, 0));
    }
    try std.testing.expectEqual(@as(i64, now_ms + 10_001), try dueAt(1, .{
        .waits_ms = waits,
        .retry_after_deadline_ms = now_ms + 10_000,
        .retry_after_ms = 6_000,
    }, now_ms, 0));
    try std.testing.expectEqual(@as(i64, now_ms + 6_001), try dueAt(1, .{
        .waits_ms = waits,
        .retry_after_deadline_ms = now_ms + 3_000,
        .retry_after_ms = 6_000,
    }, now_ms, 0));
    try std.testing.expectError(error.InvalidAttemptOrdinal, dueAt(4, .{
        .waits_ms = waits,
        .retry_after_deadline_ms = std.math.maxInt(i64),
    }, now_ms, 0));
    const extreme_delay: u64 = 9_223_372_036_854_775_000;
    try std.testing.expectEqual(@as(i64, now_ms + 2_001), try dueAt(1, .{
        .waits_ms = waits,
        .retry_after_ms = extreme_delay,
    }, now_ms, 0));
    try std.testing.expectEqual(@as(i64, now_ms + 10_001), try dueAt(1, .{
        .waits_ms = waits,
        .retry_after_ms = extreme_delay,
        .retry_after_deadline_ms = now_ms + 10_000,
    }, now_ms, 0));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), try dueAt(1, .{
        .waits_ms = waits,
        .retry_after_deadline_ms = std.math.maxInt(i64),
    }, now_ms, 499));
    try std.testing.expectError(error.Overflow, dueAt(1, .{ .waits_ms = waits }, std.math.maxInt(i64) - 1, 0));
}

test "configured waits must name a deadline from now" {
    try validateWaits(default_waits_ms, 0);
    try std.testing.expectError(error.InvalidRetryWait, validateWaits(.{ 2_000, 0, 8_000 }, 0));
    try std.testing.expectError(error.InvalidRetryWait, validateWaits(.{ 2_000, 4_000, 8_000 }, std.math.maxInt(i64) - 4_000));
}

test "retry jitter is positive and bounded after every backoff and provider floor" {
    const now: i64 = 31_000;
    const cases = [_]struct { delay: ?u64 = null, date: ?i64 = null, floor: i64 }{
        .{ .floor = 33_000 },
        .{ .delay = 500, .floor = 33_000 },
        .{ .delay = 7_000, .floor = 38_000 },
        .{ .date = 40_000, .floor = 40_000 },
        .{ .delay = 7_000, .date = 35_000, .floor = 38_000 },
        .{ .delay = 7_000, .date = 40_000, .floor = 40_000 },
    };
    for (cases) |case| {
        for (0..501) |draw| {
            const due = try dueAt(1, .{
                .waits_ms = default_waits_ms,
                .retry_after_ms = case.delay,
                .retry_after_deadline_ms = case.date,
            }, now, draw);
            try std.testing.expect(due > case.floor);
            try std.testing.expect(due <= case.floor + 500);
            if (draw == 0) try std.testing.expectEqual(case.floor + 1, due);
            if (draw == 499) try std.testing.expectEqual(case.floor + 500, due);
        }
        const maximal_draw = try dueAt(1, .{
            .waits_ms = default_waits_ms,
            .retry_after_ms = case.delay,
            .retry_after_deadline_ms = case.date,
        }, now, std.math.maxInt(u64));
        try std.testing.expect(maximal_draw > case.floor);
        try std.testing.expect(maximal_draw <= case.floor + 500);
    }
    for ([_]u64{ 1, 2, 3 }) |ordinal| {
        const waits: Waits = .{ 1, 4, 8 };
        const due = try dueAt(ordinal, .{ .waits_ms = waits }, 0, 1);
        const expected = [_]i64{ 2, 5, 10 };
        try std.testing.expectEqual(expected[ordinal - 1], due);
    }
}

test "an attempt is final from the maximum on, and no attempt before it is" {
    const Row = struct { attempt: u64, final: bool };
    for ([_]Row{
        .{ .attempt = 0, .final = false },
        .{ .attempt = 1, .final = false },
        .{ .attempt = maximum_attempts - 1, .final = false },
        .{ .attempt = maximum_attempts, .final = true },
        .{ .attempt = maximum_attempts + 1, .final = true },
        .{ .attempt = std.math.maxInt(u64), .final = true },
    }) |row| try std.testing.expectEqual(row.final, isFinal(row.attempt));
}
