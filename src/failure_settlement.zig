const std = @import("std");
const failure_class = @import("failure_class.zig");
const retry_policy = @import("retry_policy.zig");

pub const Class = union(enum) {
    ordinary,
    effort_change_refused,
    context_overflow,
    retryable: retry_policy.Input,
    refreshed,
    refresh_unsent: retry_policy.Input,
};

pub const Settling = union(enum) {
    ordinary,
    context_overflow,
    retryable: retry_policy.Input,
    refreshed,
    refresh_unsent: retry_policy.Input,
    effort_refused,

    pub fn of(class: Class, refused_revision: ?u64, attempt_ordinal: u64) Settling {
        return switch (class) {
            .ordinary => .ordinary,
            .context_overflow => .context_overflow,
            .retryable => |policy| .{ .retryable = policy },
            .refreshed => .refreshed,
            .refresh_unsent => |policy| .{ .refresh_unsent = policy },
            .effort_change_refused => if (refused_revision == null)
                .ordinary
            else if (retry_policy.isFinal(attempt_ordinal))
                .{ .retryable = .{ .waits_ms = retry_policy.default_waits_ms } }
            else
                .effort_refused,
        };
    }

    pub fn keepsRefreshClaim(settling: Settling) bool {
        return settling != .refresh_unsent;
    }

    pub fn reading(settling: Settling, attempt_ordinal: u64, code: []const u8) Reading {
        const close = settling.closing(attempt_ordinal, code);
        return .{
            .draws_random = settling == .retryable or settling == .refresh_unsent,
            .closes = close != null,
            .counts_children = if (close) |closed| closed.fillsContext() else false,
        };
    }

    pub fn settle(settling: Settling, code: []const u8, facts: Facts) Refusal!Settlement {
        switch (settling) {
            .refreshed => if (!facts.refresh_claimed or retry_policy.isFinal(facts.attempt_ordinal)) return error.StaleAttemptBinding,
            .retryable, .refresh_unsent => |policy| try retry_policy.check(facts.attempt_ordinal, policy),
            .ordinary, .context_overflow, .effort_refused => {},
        }
        const close = settling.closing(facts.attempt_ordinal, code) orelse return .{ .retries = switch (settling) {
            .retryable, .refresh_unsent => |policy| .{ .policy = .{ .attempt_ordinal = facts.attempt_ordinal, .input = policy, .random = facts.random } },
            .ordinary, .context_overflow, .refreshed, .effort_refused => .soon,
        } };
        const after: After = if (facts.compact and close != .retry_exhausted)
            .continues
        else if (facts.turn_open)
            .{ .closes = close }
        else
            return error.StaleAttemptBinding;
        return .{ .resolves = .{ .resolution = close.resolution(), .last_failure_code = close.cause(code), .after = after } };
    }

    fn closing(settling: Settling, attempt_ordinal: u64, code: []const u8) ?Close {
        return switch (settling) {
            .ordinary => .{ .failed = code },
            .context_overflow => .resource_exceeded,
            .refreshed, .effort_refused => null,
            .retryable, .refresh_unsent => if (retry_policy.isFinal(attempt_ordinal)) .retry_exhausted else null,
        };
    }
};

pub const Reading = struct { draws_random: bool, closes: bool, counts_children: bool };

pub const Facts = struct {
    attempt_ordinal: u64,
    compact: bool,
    turn_open: bool,
    refresh_claimed: bool,
    random: u64,
};

pub const Close = union(enum) {
    failed: []const u8,
    resource_exceeded,
    retry_exhausted,

    pub fn fillsContext(close: Close) bool {
        return switch (close) {
            .failed => |code| failure_class.of(code) == .overflow,
            .resource_exceeded => true,
            .retry_exhausted => false,
        };
    }

    fn resolution(close: Close) []const u8 {
        return switch (close) {
            .failed => |code| code,
            .resource_exceeded => "context_overflow",
            .retry_exhausted => "retry_exhausted",
        };
    }

    fn cause(close: Close, code: []const u8) ?[]const u8 {
        return switch (close) {
            .failed => null,
            .resource_exceeded, .retry_exhausted => code,
        };
    }
};

pub const After = union(enum) { continues, closes: Close };

pub const Resolved = struct {
    resolution: []const u8,
    last_failure_code: ?[]const u8,
    after: After,
};

pub const Due = union(enum) {
    soon,
    policy: struct { attempt_ordinal: u64, input: retry_policy.Input, random: u64 },

    pub fn at(due: Due, now_ms: i64) Refusal!u64 {
        return switch (due) {
            .soon => @intCast(@max(1, now_ms)),
            .policy => |policy| std.math.cast(u64, try retry_policy.dueAt(policy.attempt_ordinal, policy.input, now_ms, policy.random)) orelse error.IntegerOutOfRange,
        };
    }
};

pub const Settlement = union(enum) {
    resolves: Resolved,
    retries: Due,
};

pub const Refusal = error{ StaleAttemptBinding, IntegerOutOfRange, InvalidAttemptOrdinal, InvalidRetryWait, Overflow };

test "a refused effort change settles as ordinary without a source, retries while attempts remain, and exhausts at the last" {
    const Row = struct { class: Class, revision: ?u64, attempt: u64, want: Settling };
    const policy: retry_policy.Input = .{ .waits_ms = .{ 1, 2, 3 }, .retry_after_ms = 7 };
    const exhausted: Settling = .{ .retryable = .{ .waits_ms = retry_policy.default_waits_ms } };
    for ([_]Row{
        .{ .class = .ordinary, .revision = 5, .attempt = 1, .want = .ordinary },
        .{ .class = .context_overflow, .revision = null, .attempt = 4, .want = .context_overflow },
        .{ .class = .refreshed, .revision = 5, .attempt = 2, .want = .refreshed },
        .{ .class = .{ .refresh_unsent = policy }, .revision = 5, .attempt = 2, .want = .{ .refresh_unsent = policy } },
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
        .{ .settling = policy, .attempt = 4, .code = "ResourceExceeded", .want = .{ .draws_random = true, .closes = true, .counts_children = false } },
    }) |row| try std.testing.expectEqual(row.want, row.settling.reading(row.attempt, row.code));
}

test "a failure resolves its attempt and closes or continues the turn, or schedules the next attempt" {
    const open: Facts = .{ .attempt_ordinal = 1, .compact = false, .turn_open = true, .refresh_claimed = false, .random = 7 };
    const policy: retry_policy.Input = .{ .waits_ms = retry_policy.default_waits_ms };
    const Row = struct { settling: Settling, facts: Facts, want: Refusal!Settlement };
    const code = "provider_http_500";
    const rows = [_]Row{
        .{ .settling = .ordinary, .facts = open, .want = .{ .resolves = .{ .resolution = code, .last_failure_code = null, .after = .{ .closes = .{ .failed = code } } } } },
        .{ .settling = .ordinary, .facts = .{ .attempt_ordinal = 1, .compact = true, .turn_open = false, .refresh_claimed = false, .random = 0 }, .want = .{ .resolves = .{ .resolution = code, .last_failure_code = null, .after = .continues } } },
        .{ .settling = .ordinary, .facts = .{ .attempt_ordinal = 1, .compact = false, .turn_open = false, .refresh_claimed = false, .random = 0 }, .want = error.StaleAttemptBinding },
        .{ .settling = .context_overflow, .facts = open, .want = .{ .resolves = .{ .resolution = "context_overflow", .last_failure_code = code, .after = .{ .closes = .resource_exceeded } } } },
        .{ .settling = .context_overflow, .facts = .{ .attempt_ordinal = 2, .compact = true, .turn_open = true, .refresh_claimed = false, .random = 0 }, .want = .{ .resolves = .{ .resolution = "context_overflow", .last_failure_code = code, .after = .continues } } },
        .{ .settling = .context_overflow, .facts = .{ .attempt_ordinal = 2, .compact = false, .turn_open = false, .refresh_claimed = false, .random = 0 }, .want = error.StaleAttemptBinding },
        .{ .settling = .refreshed, .facts = .{ .attempt_ordinal = 1, .compact = false, .turn_open = false, .refresh_claimed = true, .random = 0 }, .want = .{ .retries = .soon } },
        .{ .settling = .refreshed, .facts = .{ .attempt_ordinal = 3, .compact = false, .turn_open = false, .refresh_claimed = true, .random = 0 }, .want = .{ .retries = .soon } },
        .{ .settling = .refreshed, .facts = .{ .attempt_ordinal = 4, .compact = false, .turn_open = false, .refresh_claimed = true, .random = 0 }, .want = error.StaleAttemptBinding },
        .{ .settling = .refreshed, .facts = .{ .attempt_ordinal = 1, .compact = false, .turn_open = true, .refresh_claimed = false, .random = 0 }, .want = error.StaleAttemptBinding },
        .{ .settling = .effort_refused, .facts = .{ .attempt_ordinal = 3, .compact = false, .turn_open = false, .refresh_claimed = false, .random = 0 }, .want = .{ .retries = .soon } },
        .{ .settling = .{ .refresh_unsent = policy }, .facts = .{ .attempt_ordinal = 1, .compact = false, .turn_open = false, .refresh_claimed = true, .random = 7 }, .want = .{ .retries = .{ .policy = .{ .attempt_ordinal = 1, .input = policy, .random = 7 } } } },
        .{ .settling = .{ .refresh_unsent = policy }, .facts = .{ .attempt_ordinal = 4, .compact = false, .turn_open = true, .refresh_claimed = true, .random = 0 }, .want = .{ .resolves = .{ .resolution = "retry_exhausted", .last_failure_code = code, .after = .{ .closes = .retry_exhausted } } } },
        .{ .settling = .{ .retryable = policy }, .facts = open, .want = .{ .retries = .{ .policy = .{ .attempt_ordinal = 1, .input = policy, .random = 7 } } } },
        .{ .settling = .{ .retryable = policy }, .facts = .{ .attempt_ordinal = 3, .compact = false, .turn_open = false, .refresh_claimed = false, .random = 0 }, .want = .{ .retries = .{ .policy = .{ .attempt_ordinal = 3, .input = policy, .random = 0 } } } },
        .{ .settling = .{ .retryable = policy }, .facts = .{ .attempt_ordinal = 4, .compact = false, .turn_open = true, .refresh_claimed = false, .random = 0 }, .want = .{ .resolves = .{ .resolution = "retry_exhausted", .last_failure_code = code, .after = .{ .closes = .retry_exhausted } } } },
        .{ .settling = .{ .retryable = policy }, .facts = .{ .attempt_ordinal = 4, .compact = true, .turn_open = true, .refresh_claimed = false, .random = 0 }, .want = .{ .resolves = .{ .resolution = "retry_exhausted", .last_failure_code = code, .after = .{ .closes = .retry_exhausted } } } },
        .{ .settling = .{ .retryable = policy }, .facts = .{ .attempt_ordinal = 4, .compact = false, .turn_open = false, .refresh_claimed = false, .random = 0 }, .want = error.StaleAttemptBinding },
        .{ .settling = .{ .retryable = policy }, .facts = .{ .attempt_ordinal = 0, .compact = false, .turn_open = true, .refresh_claimed = false, .random = 0 }, .want = error.InvalidAttemptOrdinal },
        .{ .settling = .{ .retryable = .{ .waits_ms = .{ 0, 1, 1 } } }, .facts = open, .want = error.InvalidRetryWait },
        .{ .settling = .{ .retryable = .{ .waits_ms = .{ 0, 1, 1 } } }, .facts = .{ .attempt_ordinal = 4, .compact = false, .turn_open = true, .refresh_claimed = false, .random = 0 }, .want = error.InvalidRetryWait },
    };
    for (rows) |row| {
        const got = row.settling.settle(code, row.facts);
        if (row.want) |want| try std.testing.expectEqualDeep(want, try got) else |err| try std.testing.expectError(err, got);
    }
}

test "a scheduled retry is due soon at the clock, or when the retry policy says" {
    const policy: retry_policy.Input = .{ .waits_ms = retry_policy.default_waits_ms };
    const Row = struct { due: Due, now_ms: i64, want: Refusal!u64 };
    for ([_]Row{
        .{ .due = .soon, .now_ms = 1_000, .want = 1_000 },
        .{ .due = .soon, .now_ms = 0, .want = 1 },
        .{ .due = .{ .policy = .{ .attempt_ordinal = 1, .input = policy, .random = 0 } }, .now_ms = 1_000, .want = 3_001 },
        .{ .due = .{ .policy = .{ .attempt_ordinal = 3, .input = policy, .random = 0 } }, .now_ms = 1_000, .want = 9_001 },
        .{ .due = .{ .policy = .{ .attempt_ordinal = 1, .input = .{ .waits_ms = retry_policy.default_waits_ms, .retry_after_deadline_ms = -9_000 }, .random = 0 } }, .now_ms = -10_000, .want = error.IntegerOutOfRange },
        .{ .due = .{ .policy = .{ .attempt_ordinal = 1, .input = policy, .random = 0 } }, .now_ms = std.math.maxInt(i64), .want = error.Overflow },
    }) |row| {
        const got = row.due.at(row.now_ms);
        if (row.want) |want| try std.testing.expectEqual(want, try got) else |err| try std.testing.expectError(err, got);
    }
}
