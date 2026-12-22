const std = @import("std");
const watch = @import("github_pr_watch.zig");
const transport_policy = @import("transport_policy.zig");

pub const Refused = error{ RateLimited, AuthenticationFailed, AccessDenied, HttpFailure };

pub const Reply = struct {
    pub const Limit = enum { primary, secondary };
    const max_url_bytes = @import("url").max_url_bytes;
    pub const PathBuffer = [max_url_bytes]u8;
    const RedirectError = error{ CrossOriginRedirectRefused, HttpFailure, TooManyRedirects };
    const max_redirects = 5;

    status: u16,
    body_limit: ?Limit = null,
    retry_after: ?[]const u8 = null,
    rate_reset: ?[]const u8 = null,
    rate_remaining: ?[]const u8 = null,

    pub fn exhausted(self: Reply) bool {
        const remaining = self.rate_remaining orelse return false;
        return std.mem.eql(u8, remaining, "0");
    }

    pub fn limit(self: Reply) ?Limit {
        if (self.body_limit == .secondary) return .secondary;
        if (self.status == 429 or self.status == 403) {
            if (self.retry_after != null) return .secondary;
            if (self.exhausted()) return .primary;
            if (self.status == 429) return .secondary;
        }
        return self.body_limit;
    }

    pub fn admit(self: Reply) Refused!void {
        if (self.status == 401) return error.AuthenticationFailed;
        if (self.limit() != null) return error.RateLimited;
        if (self.status == 403 or self.status == 404) return error.AccessDenied;
        if (self.status != 200) return error.HttpFailure;
    }

    pub fn isRedirect(self: Reply) bool {
        return switch (self.status) {
            301, 302, 303, 307, 308 => true,
            else => false,
        };
    }

    pub fn redirect(self: Reply, current: []const u8, location: ?[]const u8, hops: usize, out: *PathBuffer) RedirectError!?[]const u8 {
        if (!self.isRedirect()) return null;
        const ref = location orelse return error.HttpFailure;
        if (ref.len == 0 or ref.len > out.len or std.mem.indexOfAny(u8, ref, "\\ \r\n\t") != null) return error.HttpFailure;
        if (std.mem.startsWith(u8, ref, "///")) return error.HttpFailure;
        if (std.mem.indexOfAny(u8, ref, ":/?#")) |i| {
            if (ref[i] == ':') _ = std.Uri.parse(ref) catch return error.HttpFailure;
        }
        const base = std.Uri.parse(current) catch return error.HttpFailure;
        const host = base.host orelse return error.HttpFailure;
        var scratch: [3 * max_url_bytes]u8 = undefined;
        @memcpy(scratch[0..ref.len], ref);
        var space: []u8 = &scratch;
        const dest = std.Uri.resolveInPlace(base, ref.len, &space) catch return error.HttpFailure;
        const default_port: u16 = if (std.ascii.eqlIgnoreCase(base.scheme, "https")) 443 else 80;
        if (dest.user != null or dest.host == null or !std.ascii.eqlIgnoreCase(base.scheme, dest.scheme) or
            !std.ascii.eqlIgnoreCase(host.percent_encoded, dest.host.?.percent_encoded) or
            (base.port orelse default_port) != (dest.port orelse default_port)) return error.CrossOriginRedirectRefused;
        if (hops >= max_redirects) return error.TooManyRedirects;
        return std.fmt.bufPrint(out, "{f}", .{dest.fmt(.{ .path = true, .query = true })}) catch return error.HttpFailure;
    }

    pub fn pauseUntil(self: Reply, now: i64) ?i64 {
        if (self.exhausted() or self.body_limit == .primary) return self.retryAt(now) orelse now +| 60;
        if (self.status >= 300 or self.body_limit != null) return self.retryAfter(now);
        return null;
    }

    pub fn retryAfter(self: Reply, now: i64) ?i64 {
        if (self.isRedirect()) return null;
        var when = now;
        if (self.retry_after) |header| {
            if (transport_policy.parseRetryAfter(header, now)) |constraint| {
                when = switch (constraint) {
                    .delay_ms => |delay_ms| now +| @as(i64, @intCast(delay_ms / 1000)),
                    .deadline_ms => |deadline_ms| @max(when, @divFloor(deadline_ms, 1000)),
                };
            } else if (header.len > 0 and allDigits(header)) when = std.math.maxInt(i64);
        }
        return if (when > now) @min(when, now +| watch.max_retry_seconds) else null;
    }

    fn retryAt(self: Reply, now: i64) ?i64 {
        var when = self.retryAfter(now) orelse now;
        if (self.rate_reset) |header| {
            if (std.fmt.parseInt(i64, header, 10)) |reset| {
                when = @max(when, reset);
            } else |_| {}
        }
        return if (when > now) @min(when, now +| watch.max_retry_seconds) else null;
    }
};

fn allDigits(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

test "GitHub replies distinguish rate limits from access denial and successful exhaustion" {
    const Row = struct { reply: Reply, want: Refused!void };
    for ([_]Row{
        .{ .reply = .{ .status = 200 }, .want = {} },
        .{ .reply = .{ .status = 200, .rate_remaining = "0", .retry_after = "5" }, .want = {} },
        .{ .reply = .{ .status = 200, .body_limit = .primary }, .want = error.RateLimited },
        .{ .reply = .{ .status = 200, .body_limit = .secondary }, .want = error.RateLimited },
        .{ .reply = .{ .status = 403, .body_limit = .secondary }, .want = error.RateLimited },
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

test "GitHub GET redirects follow only the current API origin within the hop budget" {
    const Text = []const u8;
    const base = "https://api.github.com/repos/old/name/issues?page=1";
    const Row = struct {
        location: ?Text,
        url: Text = base,
        want: Reply.RedirectError!Text,
    };
    for ([_]u16{ 301, 302, 303, 307, 308 }) |status| {
        for ([_]Row{
            .{ .location = "https://api.github.com/repositories/44/issues", .want = "/repositories/44/issues" },
            .{ .location = "HTTPS://API.GITHUB.COM:443/new", .want = "/new" },
            .{ .location = "//api.github.com/new", .want = "/new" },
            .{ .location = "/new?q=x%2Fy#part", .want = "/new?q=x%2Fy" },
            .{ .location = "../renamed/issues?page=1", .want = "/repos/old/renamed/issues?page=1" },
            .{ .location = "?page=2", .want = "/repos/old/name/issues?page=2" },
            .{ .location = "http://127.0.0.1:9000/new", .url = "http://127.0.0.1:9000/old", .want = "/new" },
            .{ .location = "http://api.github.com/new", .want = error.CrossOriginRedirectRefused },
            .{ .location = "https://api.github.com:444/new", .want = error.CrossOriginRedirectRefused },
            .{ .location = "//api.github.com.example/new", .want = error.CrossOriginRedirectRefused },
            .{ .location = "https://api.github.com@example.org/new", .want = error.CrossOriginRedirectRefused },
            .{ .location = "http://127.0.0.1/new", .url = "http://127.0.0.1:9000/old", .want = error.CrossOriginRedirectRefused },
            .{ .location = null, .want = error.HttpFailure },
            .{ .location = "", .want = error.HttpFailure },
            .{ .location = base, .want = "/repos/old/name/issues?page=1" },
            .{ .location = "https://other.example:bad/x", .want = error.HttpFailure },
            .{ .location = "///other.example/path", .want = error.HttpFailure },
        }) |row| {
            var buffer: Reply.PathBuffer = undefined;
            const reply: Reply = .{ .status = status };
            for ([_]usize{ 0, 4, 5 }) |hops| {
                const actual = reply.redirect(row.url, row.location, hops, &buffer);
                if (row.want) |path| {
                    if (hops == 5) {
                        try std.testing.expectError(error.TooManyRedirects, actual);
                    } else try std.testing.expectEqualStrings(path, (try actual).?);
                } else |err| try std.testing.expectError(err, actual);
            }
        }
    }
    for ([_]u16{ 200, 300, 304, 305, 401, 403, 429, 500 }) |status| {
        const reply: Reply = .{ .status = status };
        var buffer: Reply.PathBuffer = undefined;
        try std.testing.expect(try reply.redirect(base, "https://elsewhere.example", 5, &buffer) == null);
    }
}
