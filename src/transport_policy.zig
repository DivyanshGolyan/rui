const std = @import("std");
const codec_abi = @import("codec_abi.zig");

pub const RetryDelay = struct { ms: ?u64 = null, deadline_ms: ?i64 = null };

pub const Disposition = enum {
    success,
    permanent_http,
    temporary_http,
    temporary_connection,
    permanent_transport,
    tls_verification_failure,
    invalid_headers,

    pub fn answered(self: Disposition) bool {
        return switch (self) {
            .permanent_http, .temporary_http => true,
            else => false,
        };
    }

    pub fn retainsResponse(self: Disposition) bool {
        return self == .success or self.answered();
    }
};

pub const Evidence = struct {
    disposition: Disposition,
    cause: Cause = .complete,
    http_status: u16 = 0,
    retry_after_ms: ?u64 = null,
    retry_after_deadline_ms: ?i64 = null,
};

pub const Refusal = codec_abi.Refusal;

const refusal_prefix = "provider_";

pub fn refusalCode(refusal: Refusal) []const u8 {
    return switch (refusal) {
        inline else => |known| refusal_prefix ++ @tagName(known),
    };
}

pub fn refusalOfCode(code: []const u8) ?Refusal {
    if (!std.mem.startsWith(u8, code, refusal_prefix)) return null;
    return std.meta.stringToEnum(Refusal, code[refusal_prefix.len..]);
}

pub const Quota = struct {
    refusal: Refusal,
    resets_at: ?u64 = null,

    pub fn admits(refusal: Refusal) bool {
        return refusal == .quota or refusal == .plan;
    }

    pub fn ofFailureCode(code: []const u8) ?Refusal {
        const refusal = refusalOfCode(code) orelse return null;
        return if (admits(refusal)) refusal else null;
    }

    pub fn failureCode(self: Quota) []const u8 {
        return refusalCode(self.refusal);
    }

    pub const max_bytes = 512;

    pub fn format(self: Quota, buffer: *[max_bytes]u8) []const u8 {
        return std.fmt.bufPrint(buffer, "{{\"refusal\":\"{t}\",\"resets_at\":{?d}}}", .{
            self.refusal, self.resets_at,
        }) catch unreachable;
    }

    pub fn parse(bytes: []const u8) ?Quota {
        const head = "{\"refusal\":\"";
        const middle = "\",\"resets_at\":";
        if (!std.mem.startsWith(u8, bytes, head) or !std.mem.endsWith(u8, bytes, "}")) return null;
        const rest = bytes[head.len .. bytes.len - 1];
        const split = std.mem.indexOf(u8, rest, middle) orelse return null;
        const refusal = std.meta.stringToEnum(Refusal, rest[0..split]) orelse return null;
        if (!admits(refusal)) return null;
        const reset = rest[split + middle.len ..];
        if (std.mem.eql(u8, reset, "null")) return .{ .refusal = refusal };
        if (reset.len == 0 or (reset.len > 1 and reset[0] == '0')) return null;
        for (reset) |byte| if (!std.ascii.isDigit(byte)) return null;
        return .{ .refusal = refusal, .resets_at = std.fmt.parseInt(u64, reset, 10) catch return null };
    }
};

pub const CaptureFailure = enum { scratch_exhausted, write_failed, seal_failed };

pub const TransferOutcome = union(enum) {
    response_capture_failed: CaptureFailure,
    request_source_failed,
    transport_finished: Evidence,
};

pub const Cause = enum {
    complete,
    sink_refused,
    sink_failed,
    body_failed,
    rejected_headers,
    encoded_response,
    untrusted_peer,
    proxy_auth_required,
    proxy_refused,
    proxy_failed,
    resolve_failed,
    connect_failed,
    connect_timeout,
    tls_failed,
    connection_lost,
    protocol_error,
    reset_by_peer,
    refused,
    peer_silent,
    inactive,
    local_failure,
};

pub const Finished = struct {
    cause: Cause,
    status: ?u16,
    headers_local_failure: bool = false,
    should_retry: ?bool = null,
    retry_after_ms: ?u64 = null,
    retry_after_deadline_ms: ?i64 = null,

    fn directive(finished: Finished) ?bool {
        const status = finished.status orelse return null;
        return if (status >= 400 and status != 401) finished.should_retry else null;
    }
};

pub fn outcome(finished: Finished) error{InvalidHttpEvidence}!TransferOutcome {
    const disposition: Disposition = switch (finished.cause) {
        .sink_refused => return .{ .response_capture_failed = .scratch_exhausted },
        .sink_failed => return .{ .response_capture_failed = .write_failed },
        .body_failed => return .request_source_failed,
        .complete => return .{ .transport_finished = try answered(finished) },
        .rejected_headers => if (finished.headers_local_failure) .permanent_transport else .invalid_headers,
        .encoded_response => .invalid_headers,
        .untrusted_peer => .tls_verification_failure,
        .proxy_auth_required, .proxy_refused => .permanent_transport,
        .proxy_failed,
        .resolve_failed,
        .connect_failed,
        .connect_timeout,
        .tls_failed,
        .connection_lost,
        .protocol_error,
        .reset_by_peer,
        .refused,
        .peer_silent,
        .inactive,
        => if (finished.directive() == false) .permanent_transport else .temporary_connection,
        .local_failure => .permanent_transport,
    };
    return .{ .transport_finished = .{
        .disposition = disposition,
        .cause = finished.cause,
        .retry_after_ms = finished.retry_after_ms,
        .retry_after_deadline_ms = finished.retry_after_deadline_ms,
    } };
}

pub fn mayReconnect(cause: Cause) bool {
    const finished = outcome(.{ .cause = cause, .status = null }) catch return false;
    return finished == .transport_finished and finished.transport_finished.disposition == .temporary_connection;
}

test "a connection may come back after a network failure, but not after an untrusted peer or a local fault" {
    for ([_]Cause{ .resolve_failed, .connect_failed, .connect_timeout, .proxy_failed, .tls_failed, .connection_lost }) |cause| try std.testing.expect(mayReconnect(cause));
    for ([_]Cause{ .untrusted_peer, .proxy_auth_required, .proxy_refused, .local_failure, .complete, .sink_refused, .body_failed }) |cause| try std.testing.expect(!mayReconnect(cause));
}

fn causeWords(cause: Cause) []const u8 {
    return switch (cause) {
        .complete => "",
        .sink_refused, .sink_failed, .body_failed, .local_failure => "local failure",
        .rejected_headers => "headers rejected",
        .encoded_response => "unreadable response encoding",
        .untrusted_peer => "certificate not trusted",
        .proxy_auth_required => "proxy needs sign-in",
        .proxy_refused => "proxy refused",
        .proxy_failed => "proxy failed",
        .resolve_failed => "name not found",
        .connect_failed => "could not connect",
        .connect_timeout => "connect timed out",
        .tls_failed => "TLS failed",
        .connection_lost => "connection dropped",
        .protocol_error => "protocol error",
        .reset_by_peer => "connection reset",
        .refused => "connection refused",
        .peer_silent => "no reply in time",
        .inactive => "no activity",
    };
}

pub fn unansweredWords(finished: TransferOutcome) ?[]const u8 {
    return switch (finished) {
        .transport_finished => |evidence| if (evidence.disposition.answered() or evidence.disposition == .success) null else causeWords(evidence.cause),
        .response_capture_failed, .request_source_failed => null,
    };
}

fn answered(finished: Finished) error{InvalidHttpEvidence}!Evidence {
    const status = finished.status orelse return error.InvalidHttpEvidence;
    if (status < 100 or status > 599) return error.InvalidHttpEvidence;
    const retry = finished.directive() orelse (status == 408 or status == 429 or status >= 500);
    return .{
        .disposition = if (status >= 200 and status < 300)
            .success
        else if (retry)
            .temporary_http
        else
            .permanent_http,
        .http_status = status,
        .retry_after_ms = finished.retry_after_ms,
        .retry_after_deadline_ms = finished.retry_after_deadline_ms,
    };
}

pub const RetryAfter = union(enum) {
    delay_ms: u64,
    deadline_ms: i64,
};

pub fn parseRetryAfter(value: []const u8, now_seconds: i64) ?RetryAfter {
    if (value.len == 0 or value.len > 128) return null;
    if (std.fmt.parseInt(u64, value, 10)) |seconds| {
        const delay_ms = std.math.mul(u64, seconds, 1000) catch return null;
        return .{ .delay_ms = checkedDelay(delay_ms, now_seconds) orelse return null };
    } else |_| {}
    const due_seconds = parseHttpDate(value, now_seconds) orelse return null;
    return .{ .deadline_ms = std.math.mul(i64, due_seconds, 1000) catch return null };
}

pub fn parseRetryAfterMs(value: []const u8, now_seconds: i64) ?u64 {
    return checkedDelay(digits(u64, value) orelse return null, now_seconds);
}

fn checkedDelay(delay_ms: u64, now_seconds: i64) ?u64 {
    const delay = std.math.cast(i64, delay_ms) orelse return null;
    const now_ms = std.math.mul(i64, now_seconds, 1000) catch return null;
    _ = std.math.add(i64, now_ms, delay) catch return null;
    return delay_ms;
}

const day_names = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
const long_day_names = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };
const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

fn parseHttpDate(value: []const u8, now_seconds: i64) ?i64 {
    var day: u8 = undefined;
    var month: u4 = undefined;
    var year: u16 = undefined;
    var time: []const u8 = undefined;
    var weekday: usize = undefined;
    if (value.len == 29 and value[3] == ',' and std.mem.endsWith(u8, value, " GMT")) {
        weekday = indexOf(&day_names, value[0..3]) orelse return null;
        if (value[4] != ' ' or value[7] != ' ' or value[11] != ' ' or value[16] != ' ') return null;
        day = digits(u8, value[5..7]) orelse return null;
        month = monthOf(value[8..11]) orelse return null;
        year = digits(u16, value[12..16]) orelse return null;
        time = value[17..25];
    } else if (std.mem.indexOfScalar(u8, value, ',')) |comma| {
        weekday = indexOf(&long_day_names, value[0..comma]) orelse return null;
        const rest = value[comma + 1 ..];
        if (rest.len != 23 or rest[0] != ' ' or rest[3] != '-' or rest[7] != '-' or rest[10] != ' ' or !std.mem.endsWith(u8, rest, " GMT")) return null;
        day = digits(u8, rest[1..3]) orelse return null;
        month = monthOf(rest[4..7]) orelse return null;
        const short = digits(u16, rest[8..10]) orelse return null;
        year = rfc850Year(short, now_seconds);
        time = rest[11..19];
    } else if (value.len == 24) {
        weekday = indexOf(&day_names, value[0..3]) orelse return null;
        if (value[3] != ' ' or value[7] != ' ' or value[10] != ' ' or value[19] != ' ') return null;
        month = monthOf(value[4..7]) orelse return null;
        day = if (value[8] == ' ') digits(u8, value[9..10]) orelse return null else digits(u8, value[8..10]) orelse return null;
        time = value[11..19];
        year = digits(u16, value[20..24]) orelse return null;
    } else return null;
    if (time[2] != ':' or time[5] != ':') return null;
    const hour = digits(u8, time[0..2]) orelse return null;
    const minute = digits(u8, time[3..5]) orelse return null;
    const second = digits(u8, time[6..8]) orelse return null;
    if (hour > 23 or minute > 59 or second > 60) return null;
    if (year < 1970 or day == 0 or day > daysInMonth(year, month)) return null;
    var days: i64 = daysBeforeYear(year);
    var m: u4 = 1;
    while (m < month) : (m += 1) days += daysInMonth(year, m);
    days += day - 1;
    if (@as(usize, @intCast(@mod(days + 3, 7))) != weekday) return null;
    return days * 86_400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + second;
}

/// RFC 9110 section 5.6.7: a two-digit year more than 50 years in the
/// future is the most recent past year with the same last two digits.
fn rfc850Year(short: u16, now_seconds: i64) u16 {
    const current = yearOf(@divFloor(@max(now_seconds, 0), 86_400));
    const year = current / 100 * 100 + short;
    return if (year > current + 50) year - 100 else year;
}

fn yearOf(days: i64) u16 {
    var year: u16 = @intCast(@min(1970 + @divFloor(days * 10_000, 3_652_425), 9998));
    if (daysBeforeYear(year) > days) year -= 1;
    if (daysBeforeYear(year + 1) <= days) year += 1;
    return year;
}

fn daysBeforeYear(year: u16) i64 {
    return 365 * (@as(i64, year) - 1970) + leapYearsThrough(year - 1) - leapYearsThrough(1969);
}

fn leapYearsThrough(year: u16) i64 {
    const y: i64 = year;
    return @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400);
}

fn isLeap(year: u16) bool {
    return year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
}

fn daysInMonth(year: u16, month: u4) u8 {
    return switch (month) {
        2 => if (isLeap(year)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

fn indexOf(names: []const []const u8, text: []const u8) ?usize {
    for (names, 0..) |name, index| if (std.mem.eql(u8, name, text)) return index;
    return null;
}

fn monthOf(text: []const u8) ?u4 {
    return @intCast((indexOf(&month_names, text) orelse return null) + 1);
}

fn digits(comptime T: type, text: []const u8) ?T {
    for (text) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(T, text, 10) catch null;
}

test "every refusal saves one provider code that reads back to it" {
    for (std.enums.values(Refusal)) |refusal| try std.testing.expectEqual(refusal, refusalOfCode(refusalCode(refusal)).?);
    try std.testing.expectEqualStrings("provider_quota", (Quota{ .refusal = .quota }).failureCode());
    try std.testing.expectEqualStrings("provider_model_unavailable", refusalCode(.model_unavailable));
    try std.testing.expect(refusalOfCode("quota") == null);
    try std.testing.expect(refusalOfCode("provider_http_403") == null);
    try std.testing.expect(refusalOfCode("provider_usage_limit_reached") == null);
}

test "a saved quota record reads back exactly what was written" {
    var buffer: [512]u8 = undefined;
    for ([_]Quota{
        .{ .refusal = .quota, .resets_at = 1792940000 },
        .{ .refusal = .quota },
        .{ .refusal = .plan, .resets_at = 0 },
        .{ .refusal = .quota, .resets_at = std.math.maxInt(u64) },
    }) |quota| {
        const parsed = Quota.parse(quota.format(&buffer)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(quota.refusal, parsed.refusal);
        try std.testing.expectEqual(quota.resets_at, parsed.resets_at);
    }
    for ([_]Refusal{ .quota, .plan }) |refusal| try std.testing.expectEqual(refusal, Quota.ofFailureCode((Quota{ .refusal = refusal }).failureCode()).?);
    try std.testing.expect(Quota.ofFailureCode("provider_policy") == null);
    try std.testing.expect(Quota.ofFailureCode("provider_model_unavailable") == null);
    try std.testing.expect(Quota.ofFailureCode("quota") == null);
    try std.testing.expect(Quota.ofFailureCode("provider_temporary_http_429") == null);
    for ([_][]const u8{
        "",
        "{\"refusal\":\"quota\",\"resets_at\":}",
        "{\"refusal\":\"quota\",\"resets_at\":01}",
        "{\"refusal\":\"quota\",\"resets_at\":-1}",
        "{\"refusal\":\"quota\",\"resets_at\":18446744073709551616}",
        "{\"refusal\":\"quota\",\"resets_at\":1 }",
        "{\"refusal\":\"policy\",\"resets_at\":1}",
        "{\"refusal\":\"usage_limit_reached\",\"resets_at\":1}",
        "{\"resets_at\":1,\"refusal\":\"quota\"}",
        " {\"refusal\":\"quota\",\"resets_at\":1}",
    }) |bytes| try std.testing.expect(Quota.parse(bytes) == null);
}

test "h2 endings retry only temporary connection loss and keep their Retry-After" {
    const cases = [_]struct { cause: Cause, local: bool = false, expected: Disposition }{
        .{ .cause = .connect_failed, .expected = .temporary_connection },
        .{ .cause = .resolve_failed, .expected = .temporary_connection },
        .{ .cause = .connect_timeout, .expected = .temporary_connection },
        .{ .cause = .tls_failed, .expected = .temporary_connection },
        .{ .cause = .connection_lost, .expected = .temporary_connection },
        .{ .cause = .protocol_error, .expected = .temporary_connection },
        .{ .cause = .reset_by_peer, .expected = .temporary_connection },
        .{ .cause = .refused, .expected = .temporary_connection },
        .{ .cause = .peer_silent, .expected = .temporary_connection },
        .{ .cause = .inactive, .expected = .temporary_connection },
        .{ .cause = .untrusted_peer, .expected = .tls_verification_failure },
        .{ .cause = .rejected_headers, .expected = .invalid_headers },
        .{ .cause = .rejected_headers, .local = true, .expected = .permanent_transport },
        .{ .cause = .local_failure, .expected = .permanent_transport },
        .{ .cause = .encoded_response, .expected = .invalid_headers },
        .{ .cause = .proxy_auth_required, .expected = .permanent_transport },
        .{ .cause = .proxy_refused, .expected = .permanent_transport },
        .{ .cause = .proxy_failed, .expected = .temporary_connection },
    };
    for (cases) |case| {
        const result = try outcome(.{
            .cause = case.cause,
            .status = null,
            .headers_local_failure = case.local,
            .retry_after_ms = 7_000,
            .retry_after_deadline_ms = 1_700_000_001_000,
        });
        try std.testing.expectEqual(TransferOutcome{ .transport_finished = .{
            .disposition = case.expected,
            .cause = case.cause,
            .retry_after_ms = 7_000,
            .retry_after_deadline_ms = 1_700_000_001_000,
        } }, result);
        try std.testing.expectEqualStrings(causeWords(case.cause), unansweredWords(result).?);
    }
}

test "every cause has words, an answered transfer has no unanswered cause" {
    for (std.enums.values(Cause)) |cause| {
        const words = causeWords(cause);
        try std.testing.expect((words.len == 0) == (cause == .complete));
        try std.testing.expect(words.len <= 40);
    }
    const answered_ok = try outcome(.{ .cause = .complete, .status = 200 });
    try std.testing.expectEqual(@as(?[]const u8, null), unansweredWords(answered_ok));
    const refused_answer = try outcome(.{ .cause = .complete, .status = 403 });
    try std.testing.expectEqual(@as(?[]const u8, null), unansweredWords(refused_answer));
    try std.testing.expectEqual(@as(?[]const u8, null), unansweredWords(.request_source_failed));
}

test "local capture and request failures come before transport evidence" {
    try std.testing.expectEqual(TransferOutcome{ .response_capture_failed = .scratch_exhausted }, try outcome(.{ .cause = .sink_refused, .status = 200 }));
    try std.testing.expectEqual(TransferOutcome{ .response_capture_failed = .write_failed }, try outcome(.{ .cause = .sink_failed, .status = 200 }));
    try std.testing.expectEqual(TransferOutcome.request_source_failed, try outcome(.{ .cause = .body_failed, .status = null }));
}

test "HTTP status classes and their Retry-After constraints" {
    const cases = [_]struct { status: ?u16, expected: ?Disposition }{
        .{ .status = 200, .expected = .success },
        .{ .status = 299, .expected = .success },
        .{ .status = 199, .expected = .permanent_http },
        .{ .status = 300, .expected = .permanent_http },
        .{ .status = 400, .expected = .permanent_http },
        .{ .status = 407, .expected = .permanent_http },
        .{ .status = 408, .expected = .temporary_http },
        .{ .status = 429, .expected = .temporary_http },
        .{ .status = 499, .expected = .permanent_http },
        .{ .status = 500, .expected = .temporary_http },
        .{ .status = 599, .expected = .temporary_http },
        .{ .status = 100, .expected = .permanent_http },
        .{ .status = 99, .expected = null },
        .{ .status = 600, .expected = null },
        .{ .status = null, .expected = null },
    };
    for (cases) |case| {
        const finished: Finished = .{ .cause = .complete, .status = case.status, .retry_after_ms = 12_000 };
        const expected = case.expected orelse {
            try std.testing.expectError(error.InvalidHttpEvidence, outcome(finished));
            continue;
        };
        try std.testing.expectEqual(TransferOutcome{ .transport_finished = .{
            .disposition = expected,
            .http_status = case.status.?,
            .retry_after_ms = 12_000,
        } }, try outcome(finished));
    }
}

test "only HTTP responses keep their captured body" {
    for (std.enums.values(Disposition)) |disposition| {
        const is_answer = disposition == .permanent_http or disposition == .temporary_http;
        try std.testing.expectEqual(is_answer, disposition.answered());
        try std.testing.expectEqual(disposition == .success or is_answer, disposition.retainsResponse());
    }
}

test "Retry-After preserves dates and delays without unchecked arithmetic" {
    try std.testing.expectEqual(RetryAfter{ .delay_ms = 12_000 }, parseRetryAfter("12", 1_700_000_000).?);
    try std.testing.expectEqual(RetryAfter{ .deadline_ms = 1_700_000_001_000 }, parseRetryAfter("Tue, 14 Nov 2023 22:13:21 GMT", 1_700_000_000).?);
    try std.testing.expectEqual(RetryAfter{ .deadline_ms = 1_699_999_999_000 }, parseRetryAfter("Tue, 14 Nov 2023 22:13:19 GMT", 1_700_000_000).?);
    try std.testing.expect(parseRetryAfter("9223372036854775", 1_700_000_000) == null);
    try std.testing.expect(parseRetryAfter("invalid", 1_700_000_000) == null);
    try std.testing.expect(parseRetryAfter("18446744073709551615", 1_700_000_000) == null);
}

test "HTTP-dates in all three RFC 9110 forms, and nothing else" {
    for ([_][]const u8{
        "Sun, 06 Nov 1994 08:49:37 GMT",
        "Sunday, 06-Nov-94 08:49:37 GMT",
        "Sun Nov  6 08:49:37 1994",
    }) |date| try std.testing.expectEqual(@as(?i64, 784_111_777), parseHttpDate(date, 1_700_000_000));
    try std.testing.expectEqual(@as(?i64, 0), parseHttpDate("Thu, 01 Jan 1970 00:00:00 GMT", 1_700_000_000));
    try std.testing.expectEqual(@as(?i64, 951_782_400), parseHttpDate("Tue, 29 Feb 2000 00:00:00 GMT", 1_700_000_000));
    try std.testing.expectEqual(@as(?i64, 1_700_000_001), parseHttpDate("Tuesday, 14-Nov-23 22:13:21 GMT", 1_700_000_000));
    try std.testing.expectEqual(@as(?i64, 1_700_000_001), parseHttpDate("Tue Nov 14 22:13:21 2023", 1_700_000_000));
    for ([_][]const u8{
        "Mon, 06 Nov 1994 08:49:37 GMT",
        "Sun, 06 Nov 1994 08:49:37 UTC",
        "Sun, 31 Nov 1994 08:49:37 GMT",
        "Thu, 29 Feb 2001 00:00:00 GMT",
        "Sun, 06 Nov 1994 24:00:00 GMT",
        "Sun, 06 Nov 1994 08:60:00 GMT",
        "Sun, 6 Nov 1994 08:49:37 GMT",
        "Sun, 06 Foo 1994 08:49:37 GMT",
        "Wed, 31 Dec 1969 23:59:59 GMT",
        "Sun, 06 Nov 1994 08:49:37 GMT ",
        "Sundae, 06-Nov-94 08:49:37 GMT",
        "Sun Nov 6 08:49:37 1994",
        "",
    }) |date| try std.testing.expectEqual(@as(?i64, null), parseHttpDate(date, 1_700_000_000));
}

test "an RFC 850 two-digit year is at most 50 years ahead of now" {
    const now = 1_790_000_000;
    try std.testing.expectEqual(@as(?i64, 2_840_140_800), parseHttpDate("Thursday, 01-Jan-60 00:00:00 GMT", now));
    try std.testing.expectEqual(@as(?i64, 3_345_062_400), parseHttpDate("Wednesday, 01-Jan-76 00:00:00 GMT", now));
    try std.testing.expectEqual(@as(?i64, 220_924_800), parseHttpDate("Saturday, 01-Jan-77 00:00:00 GMT", now));
}
