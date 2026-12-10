const std = @import("std");
const watch = @import("github_pr_watch.zig");
const transport_policy = @import("transport_policy.zig");

pub const optional_retry_seconds = 60;

pub const Refused = error{ RateLimited, AuthenticationFailed, AccessDenied, HttpFailure };

pub const Reply = struct {
    status: u16,
    retry_after: ?[]const u8 = null,
    rate_reset: ?[]const u8 = null,
    rate_remaining: ?[]const u8 = null,

    pub fn exhausted(self: Reply) bool {
        const remaining = self.rate_remaining orelse return false;
        return std.mem.eql(u8, remaining, "0");
    }

    pub fn admit(self: Reply) Refused!void {
        if (self.status == 429 or (self.status == 403 and (self.retry_after != null or self.exhausted()))) return error.RateLimited;
        if (self.status == 401) return error.AuthenticationFailed;
        if (self.status == 403 or self.status == 404) return error.AccessDenied;
        if (self.status != 200) return error.HttpFailure;
    }

    pub fn retryAt(self: Reply, now: i64) ?i64 {
        var when = now;
        if (self.retry_after) |header| {
            if (transport_policy.parseRetryAfter(header, now)) |constraint| {
                when = switch (constraint) {
                    .delay_ms => |delay_ms| std.math.add(i64, now, @intCast(delay_ms / 1000)) catch std.math.maxInt(i64),
                    .deadline_ms => |deadline_ms| @max(when, @divFloor(deadline_ms, 1000)),
                };
            } else if (header.len > 0 and allDigits(header)) when = std.math.maxInt(i64);
        }
        if (self.rate_reset) |header| {
            if (std.fmt.parseInt(i64, header, 10)) |reset| {
                when = @max(when, reset);
            } else |_| {}
        }
        if (when <= now) return null;
        return @min(when, std.math.add(i64, now, watch.max_retry_seconds) catch std.math.maxInt(i64));
    }

    pub fn optionalRetryAt(self: Reply, now: i64) i64 {
        return self.retryAt(now) orelse now +| optional_retry_seconds;
    }

    pub fn optional(self: Reply, reflected: bool) Optional {
        self.admit() catch |err| return switch (err) {
            error.RateLimited => .{ .dropped = .{ .limited = true } },
            error.AuthenticationFailed, error.AccessDenied => .refused,
            error.HttpFailure => .{ .dropped = .{ .limited = false } },
        };
        const cooldown: Cooldown = .{ .limited = self.exhausted() };
        return if (reflected) .{ .dropped = cooldown } else .{ .kept = cooldown };
    }
};

pub const Cooldown = struct { limited: bool };

pub const Optional = union(enum) {
    refused,
    dropped: Cooldown,
    kept: Cooldown,

    pub fn limited(self: Optional) bool {
        return switch (self) {
            .refused => false,
            .dropped, .kept => |cooldown| cooldown.limited,
        };
    }
};

fn allDigits(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

test "a reply is admitted only at 200, and a 403 is a rate limit only when it names a retry or an exhausted budget" {
    const Row = struct { reply: Reply, want: Refused!void };
    for ([_]Row{
        .{ .reply = .{ .status = 200 }, .want = {} },
        .{ .reply = .{ .status = 200, .rate_remaining = "0", .retry_after = "5" }, .want = {} },
        .{ .reply = .{ .status = 429 }, .want = error.RateLimited },
        .{ .reply = .{ .status = 403, .retry_after = "5" }, .want = error.RateLimited },
        .{ .reply = .{ .status = 403, .rate_remaining = "0" }, .want = error.RateLimited },
        .{ .reply = .{ .status = 403, .rate_remaining = "5" }, .want = error.AccessDenied },
        .{ .reply = .{ .status = 403 }, .want = error.AccessDenied },
        .{ .reply = .{ .status = 404 }, .want = error.AccessDenied },
        .{ .reply = .{ .status = 401 }, .want = error.AuthenticationFailed },
        .{ .reply = .{ .status = 401, .rate_remaining = "0", .retry_after = "5" }, .want = error.AuthenticationFailed },
        .{ .reply = .{ .status = 500, .retry_after = "5" }, .want = error.HttpFailure },
        .{ .reply = .{ .status = 304 }, .want = error.HttpFailure },
    }) |row| try std.testing.expectEqual(row.want, row.reply.admit());
}

test "PRW-15 rate limits expose only bounded retry times" {
    const now = 1000;
    const date_now = 1_700_000_000;
    const Row = struct { reply: Reply, at: i64, want: ?i64 };
    for ([_]Row{
        .{ .reply = .{ .status = 429 }, .at = now, .want = null },
        .{ .reply = .{ .status = 429, .retry_after = "90", .rate_reset = "1300" }, .at = now, .want = 1300 },
        .{ .reply = .{ .status = 429, .retry_after = "400", .rate_reset = "1300" }, .at = now, .want = 1400 },
        .{ .reply = .{ .status = 429, .retry_after = "0" }, .at = now, .want = null },
        .{ .reply = .{ .status = 429, .retry_after = "" }, .at = now, .want = null },
        .{ .reply = .{ .status = 403, .retry_after = "999999999", .rate_remaining = "0" }, .at = now, .want = now + watch.max_retry_seconds },
        .{ .reply = .{ .status = 429, .retry_after = "99999999999999999999" }, .at = now, .want = now + watch.max_retry_seconds },
        .{ .reply = .{ .status = 429, .retry_after = "Tue, 14 Nov 2023 22:13:21 GMT" }, .at = date_now, .want = date_now + 1 },
        .{ .reply = .{ .status = 429, .retry_after = "Tuesday, 14-Nov-23 22:13:21 GMT" }, .at = date_now, .want = date_now + 1 },
        .{ .reply = .{ .status = 429, .retry_after = "Mon, 13 Nov 2023 22:13:21 GMT" }, .at = date_now, .want = null },
        .{ .reply = .{ .status = 429, .retry_after = "not a date" }, .at = date_now, .want = null },
        .{ .reply = .{ .status = 429, .rate_reset = "1200" }, .at = now, .want = 1200 },
        .{ .reply = .{ .status = 429, .rate_reset = "900" }, .at = now, .want = null },
        .{ .reply = .{ .status = 429, .rate_reset = "soon" }, .at = now, .want = null },
        .{ .reply = .{ .status = 429, .retry_after = "not a date", .rate_reset = "1200" }, .at = now, .want = 1200 },
        .{ .reply = .{ .status = 429, .rate_reset = "9223372036854775807" }, .at = std.math.maxInt(i64) - 10, .want = std.math.maxInt(i64) },
    }) |row| try std.testing.expectEqual(row.want, row.reply.retryAt(row.at));
}

test "an optional read without a retry hint waits the optional retry" {
    try std.testing.expectEqual(@as(i64, 1000 + optional_retry_seconds), (Reply{ .status = 429 }).optionalRetryAt(1000));
    try std.testing.expectEqual(@as(i64, 1090), (Reply{ .status = 429, .retry_after = "90" }).optionalRetryAt(1000));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), (Reply{ .status = 429 }).optionalRetryAt(std.math.maxInt(i64)));
}

test "an optional read keeps only an admitted reply that does not reflect the token, and cools down on a limit or an exhausted budget" {
    const Row = struct { reply: Reply, reflected: bool, want: Optional, cools: bool };
    for ([_]Row{
        .{ .reply = .{ .status = 200 }, .reflected = false, .want = .{ .kept = .{ .limited = false } }, .cools = false },
        .{ .reply = .{ .status = 200, .rate_remaining = "0" }, .reflected = false, .want = .{ .kept = .{ .limited = true } }, .cools = true },
        .{ .reply = .{ .status = 200 }, .reflected = true, .want = .{ .dropped = .{ .limited = false } }, .cools = false },
        .{ .reply = .{ .status = 200, .rate_remaining = "0" }, .reflected = true, .want = .{ .dropped = .{ .limited = true } }, .cools = true },
        .{ .reply = .{ .status = 429 }, .reflected = false, .want = .{ .dropped = .{ .limited = true } }, .cools = true },
        .{ .reply = .{ .status = 403, .rate_remaining = "0" }, .reflected = false, .want = .{ .dropped = .{ .limited = true } }, .cools = true },
        .{ .reply = .{ .status = 401 }, .reflected = false, .want = .refused, .cools = false },
        .{ .reply = .{ .status = 403 }, .reflected = false, .want = .refused, .cools = false },
        .{ .reply = .{ .status = 404 }, .reflected = true, .want = .refused, .cools = false },
        .{ .reply = .{ .status = 500, .rate_remaining = "0" }, .reflected = false, .want = .{ .dropped = .{ .limited = false } }, .cools = false },
    }) |row| {
        const verdict = row.reply.optional(row.reflected);
        try std.testing.expectEqual(row.want, verdict);
        try std.testing.expectEqual(row.cools, verdict.limited());
    }
}
