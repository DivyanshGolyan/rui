const std = @import("std");
const failure_class = @import("failure_class.zig");
const retry_policy = @import("retry_policy.zig");

pub const Class = union(enum) {
    ordinary,
    effort_change_refused,
    context_overflow,
    retryable: retry_policy.Input,
    refreshed,
};

pub const Settling = union(enum) {
    ordinary,
    context_overflow,
    retryable: retry_policy.Input,
    refreshed,
    effort_refused,

    pub fn of(class: Class, refused_revision: ?u64, attempt_ordinal: u64) Settling {
        return switch (class) {
            .ordinary => .ordinary,
            .context_overflow => .context_overflow,
            .retryable => |policy| .{ .retryable = policy },
            .refreshed => .refreshed,
            .effort_change_refused => if (refused_revision == null)
                .ordinary
            else if (retry_policy.isFinal(attempt_ordinal))
                .{ .retryable = .{ .waits_ms = retry_policy.default_waits_ms } }
            else
                .effort_refused,
        };
    }

    pub fn reading(settling: Settling, attempt_ordinal: u64, code: []const u8) Reading {
        const closes = switch (settling) {
            .ordinary, .context_overflow => true,
            .refreshed, .effort_refused => false,
            .retryable => retry_policy.isFinal(attempt_ordinal),
        };
        return .{
            .draws_random = settling == .retryable,
            .closes = closes,
            .counts_children = closes and (settling == .context_overflow or failure_class.of(code) == .overflow),
        };
    }

    pub fn settle(settling: Settling, code: []const u8, facts: Facts) Refusal!Settlement {
        return switch (settling) {
            .ordinary => resolving(code, null, .{ .failed = code }, facts.compact, facts.turn_open),
            .context_overflow => resolving("context_overflow", code, .resource_exceeded, facts.compact, facts.turn_open),
            .refreshed => if (!facts.refresh_claimed or retry_policy.isFinal(facts.attempt_ordinal))
                error.StaleAttemptBinding
            else
                .{ .retries_at = soon(facts.now_ms) },
            .effort_refused => .{ .retries_at = soon(facts.now_ms) },
            .retryable => |policy| switch (try retry_policy.decide(facts.attempt_ordinal, policy, facts.now_ms, facts.random)) {
                .schedule_at_ms => |due_at_ms| .{ .retries_at = std.math.cast(u64, due_at_ms) orelse return error.IntegerOutOfRange },
                .exhausted => resolving("retry_exhausted", code, .retry_exhausted, false, facts.turn_open),
            },
        };
    }
};

pub const Reading = struct { draws_random: bool, closes: bool, counts_children: bool };

pub const Facts = struct {
    attempt_ordinal: u64,
    compact: bool,
    turn_open: bool,
    refresh_claimed: bool,
    now_ms: i64,
    random: u64,
};

pub const Close = union(enum) {
    failed: []const u8,
    resource_exceeded,
    retry_exhausted,
};

pub const After = union(enum) { continues, closes: Close };

pub const Resolved = struct {
    resolution: []const u8,
    last_failure_code: ?[]const u8,
    after: After,
};

pub const Settlement = union(enum) {
    resolves: Resolved,
    retries_at: u64,
};

pub const Refusal = error{ StaleAttemptBinding, IntegerOutOfRange, InvalidAttemptOrdinal, InvalidRetryWait, Overflow };

fn resolving(resolution: []const u8, last_failure_code: ?[]const u8, close: Close, compact: bool, turn_open: bool) error{StaleAttemptBinding}!Settlement {
    const after: After = if (compact) .continues else if (turn_open) .{ .closes = close } else return error.StaleAttemptBinding;
    return .{ .resolves = .{ .resolution = resolution, .last_failure_code = last_failure_code, .after = after } };
}

fn soon(now_ms: i64) u64 {
    return @intCast(@max(1, now_ms));
}

test "a refused effort change settles as ordinary without a source, retries while attempts remain, and exhausts at the last" {
    const Row = struct { class: Class, revision: ?u64, attempt: u64, want: Settling };
    const policy: retry_policy.Input = .{ .waits_ms = .{ 1, 2, 3 }, .retry_after_ms = 7 };
    const exhausted: Settling = .{ .retryable = .{ .waits_ms = retry_policy.default_waits_ms } };
    for ([_]Row{
        .{ .class = .ordinary, .revision = 5, .attempt = 1, .want = .ordinary },
        .{ .class = .context_overflow, .revision = null, .attempt = 4, .want = .context_overflow },
        .{ .class = .refreshed, .revision = 5, .attempt = 2, .want = .refreshed },
        .{ .class = .{ .retryable = policy }, .revision = 5, .attempt = 4, .want = .{ .retryable = policy } },
        .{ .class = .effort_change_refused, .revision = null, .attempt = 1, .want = .ordinary },
        .{ .class = .effort_change_refused, .revision = null, .attempt = 4, .want = .ordinary },
        .{ .class = .effort_change_refused, .revision = 5, .attempt = 1, .want = .effort_refused },
        .{ .class = .effort_change_refused, .revision = 5, .attempt = 3, .want = .effort_refused },
        .{ .class = .effort_change_refused, .revision = 5, .attempt = 4, .want = exhausted },
        .{ .class = .effort_change_refused, .revision = 5, .attempt = 5, .want = exhausted },
    }) |row| try std.testing.expectEqualDeep(row.want, Settling.of(row.class, row.revision, row.attempt));
}

test "a settling failure reads the turn only when it closes, and counts children only when the close may fill the context" {
    const Row = struct { settling: Settling, attempt: u64, code: []const u8, want: Reading };
    const policy: Settling = .{ .retryable = .{ .waits_ms = retry_policy.default_waits_ms } };
    for ([_]Row{
        .{ .settling = .ordinary, .attempt = 1, .code = "provider_http_500", .want = .{ .draws_random = false, .closes = true, .counts_children = false } },
        .{ .settling = .ordinary, .attempt = 1, .code = "ResourceExceeded", .want = .{ .draws_random = false, .closes = true, .counts_children = true } },
        .{ .settling = .context_overflow, .attempt = 2, .code = "provider_http_400", .want = .{ .draws_random = false, .closes = true, .counts_children = true } },
        .{ .settling = .refreshed, .attempt = 1, .code = "ResourceExceeded", .want = .{ .draws_random = false, .closes = false, .counts_children = false } },
        .{ .settling = .effort_refused, .attempt = 1, .code = "ResourceExceeded", .want = .{ .draws_random = false, .closes = false, .counts_children = false } },
        .{ .settling = policy, .attempt = 1, .code = "ResourceExceeded", .want = .{ .draws_random = true, .closes = false, .counts_children = false } },
        .{ .settling = policy, .attempt = 3, .code = "provider_http_503", .want = .{ .draws_random = true, .closes = false, .counts_children = false } },
        .{ .settling = policy, .attempt = 4, .code = "provider_http_503", .want = .{ .draws_random = true, .closes = true, .counts_children = false } },
        .{ .settling = policy, .attempt = 4, .code = "ResourceExceeded", .want = .{ .draws_random = true, .closes = true, .counts_children = true } },
    }) |row| try std.testing.expectEqual(row.want, row.settling.reading(row.attempt, row.code));
}

test "a failure resolves its attempt and closes or continues the turn, or schedules the next attempt" {
    const open: Facts = .{ .attempt_ordinal = 1, .compact = false, .turn_open = true, .refresh_claimed = false, .now_ms = 1_000, .random = 0 };
    const policy: Settling = .{ .retryable = .{ .waits_ms = retry_policy.default_waits_ms } };
    const Row = struct { settling: Settling, facts: Facts, want: Refusal!Settlement };
    const code = "provider_http_500";
    const rows = [_]Row{
        .{ .settling = .ordinary, .facts = open, .want = .{ .resolves = .{ .resolution = code, .last_failure_code = null, .after = .{ .closes = .{ .failed = code } } } } },
        .{ .settling = .ordinary, .facts = .{ .attempt_ordinal = 1, .compact = true, .turn_open = false, .refresh_claimed = false, .now_ms = 1_000, .random = 0 }, .want = .{ .resolves = .{ .resolution = code, .last_failure_code = null, .after = .continues } } },
        .{ .settling = .ordinary, .facts = .{ .attempt_ordinal = 1, .compact = false, .turn_open = false, .refresh_claimed = false, .now_ms = 1_000, .random = 0 }, .want = error.StaleAttemptBinding },
        .{ .settling = .context_overflow, .facts = open, .want = .{ .resolves = .{ .resolution = "context_overflow", .last_failure_code = code, .after = .{ .closes = .resource_exceeded } } } },
        .{ .settling = .context_overflow, .facts = .{ .attempt_ordinal = 2, .compact = true, .turn_open = true, .refresh_claimed = false, .now_ms = 1_000, .random = 0 }, .want = .{ .resolves = .{ .resolution = "context_overflow", .last_failure_code = code, .after = .continues } } },
        .{ .settling = .context_overflow, .facts = .{ .attempt_ordinal = 2, .compact = false, .turn_open = false, .refresh_claimed = false, .now_ms = 1_000, .random = 0 }, .want = error.StaleAttemptBinding },
        .{ .settling = .refreshed, .facts = .{ .attempt_ordinal = 1, .compact = false, .turn_open = false, .refresh_claimed = true, .now_ms = 1_000, .random = 0 }, .want = .{ .retries_at = 1_000 } },
        .{ .settling = .refreshed, .facts = .{ .attempt_ordinal = 3, .compact = false, .turn_open = false, .refresh_claimed = true, .now_ms = 0, .random = 0 }, .want = .{ .retries_at = 1 } },
        .{ .settling = .refreshed, .facts = .{ .attempt_ordinal = 4, .compact = false, .turn_open = false, .refresh_claimed = true, .now_ms = 1_000, .random = 0 }, .want = error.StaleAttemptBinding },
        .{ .settling = .refreshed, .facts = .{ .attempt_ordinal = 1, .compact = false, .turn_open = true, .refresh_claimed = false, .now_ms = 1_000, .random = 0 }, .want = error.StaleAttemptBinding },
        .{ .settling = .effort_refused, .facts = .{ .attempt_ordinal = 3, .compact = false, .turn_open = false, .refresh_claimed = false, .now_ms = 1_000, .random = 0 }, .want = .{ .retries_at = 1_000 } },
        .{ .settling = .effort_refused, .facts = .{ .attempt_ordinal = 1, .compact = false, .turn_open = false, .refresh_claimed = false, .now_ms = -5, .random = 0 }, .want = .{ .retries_at = 1 } },
        .{ .settling = policy, .facts = open, .want = .{ .retries_at = 3_001 } },
        .{ .settling = policy, .facts = .{ .attempt_ordinal = 3, .compact = false, .turn_open = false, .refresh_claimed = false, .now_ms = 1_000, .random = 0 }, .want = .{ .retries_at = 9_001 } },
        .{ .settling = policy, .facts = .{ .attempt_ordinal = 4, .compact = false, .turn_open = true, .refresh_claimed = false, .now_ms = 1_000, .random = 0 }, .want = .{ .resolves = .{ .resolution = "retry_exhausted", .last_failure_code = code, .after = .{ .closes = .retry_exhausted } } } },
        .{ .settling = policy, .facts = .{ .attempt_ordinal = 4, .compact = true, .turn_open = true, .refresh_claimed = false, .now_ms = 1_000, .random = 0 }, .want = .{ .resolves = .{ .resolution = "retry_exhausted", .last_failure_code = code, .after = .{ .closes = .retry_exhausted } } } },
        .{ .settling = policy, .facts = .{ .attempt_ordinal = 4, .compact = false, .turn_open = false, .refresh_claimed = false, .now_ms = 1_000, .random = 0 }, .want = error.StaleAttemptBinding },
        .{ .settling = .{ .retryable = .{ .waits_ms = retry_policy.default_waits_ms, .retry_after_deadline_ms = -9_000 } }, .facts = .{ .attempt_ordinal = 1, .compact = false, .turn_open = true, .refresh_claimed = false, .now_ms = -10_000, .random = 0 }, .want = error.IntegerOutOfRange },
        .{ .settling = policy, .facts = .{ .attempt_ordinal = 0, .compact = false, .turn_open = true, .refresh_claimed = false, .now_ms = 1_000, .random = 0 }, .want = error.InvalidAttemptOrdinal },
        .{ .settling = .{ .retryable = .{ .waits_ms = .{ 0, 1, 1 } } }, .facts = open, .want = error.InvalidRetryWait },
        .{ .settling = policy, .facts = .{ .attempt_ordinal = 1, .compact = false, .turn_open = true, .refresh_claimed = false, .now_ms = std.math.maxInt(i64), .random = 0 }, .want = error.Overflow },
    };
    for (rows) |row| {
        const got = row.settling.settle(code, row.facts);
        if (row.want) |want| try std.testing.expectEqualDeep(want, try got) else |err| try std.testing.expectError(err, got);
    }
}
