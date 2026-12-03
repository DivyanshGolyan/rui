//! A device-code ChatGPT sign-in's usage read from ChatGPT's usage endpoint, the source the Codex app reads.
//! Response headers report usage only on a model call, so a reading taken before ChatGPT reset a window would stand
//! until the next call; this read replaces it on demand.
const std = @import("std");
const protocol = @import("protocol.zig");

/// Long enough that an open Settings screen, which reads the Host every five seconds, asks ChatGPT about once a minute.
pub const refresh_seconds = 60;
pub const max_response_bytes = 64 * 1024;
/// What `parse` may allocate for a body of `max_response_bytes`; the caller owns it, so no frame holds it.
pub const parse_scratch_bytes = max_response_bytes * 2;

const responses_suffix = "/codex/responses";
const usage_path = "/wham/usage";

/// The usage URL beside a device-code endpoint (`…/backend-api/codex/responses` → `…/backend-api/wham/usage`), or null
/// for an endpoint of another shape.
pub fn url(buffer: []u8, endpoint: []const u8) ?[]const u8 {
    const base = std.mem.cutSuffix(u8, endpoint, responses_suffix) orelse return null;
    return std.fmt.bufPrint(buffer, "{s}" ++ usage_path, .{base}) catch null;
}

pub fn managedUrl(comptime endpoint: []const u8) []const u8 {
    return comptime (std.mem.cutSuffix(u8, endpoint, responses_suffix).? ++ usage_path);
}

/// Whether a reader's ask for fresh readings is new: none yet, at least `refresh_seconds` since the last, or a clock that
/// went back (asks again rather than never).
pub fn askDue(last: ?u64, now: u64) bool {
    const at = last orelse return true;
    return now < at or now - at >= refresh_seconds;
}

/// Whether a connection's reading is missing or old enough to read again.
pub fn stale(reading: ?protocol.UsageReading, now: u64) bool {
    const seen = reading orelse return true;
    return now < seen.observed_at or now - seen.observed_at >= refresh_seconds;
}

const Window = struct {
    used_percent: ?f64 = null,
    limit_window_seconds: ?u64 = null,
    reset_at: ?u64 = null,
};

const Body = struct {
    rate_limit: ?struct {
        primary_window: ?Window = null,
        secondary_window: ?Window = null,
    } = null,
};

pub const Windows = struct { primary: ?protocol.UsageWindow = null, secondary: ?protocol.UsageWindow = null };

/// The two windows of the plan's main limit, in the units the response headers use (used percent, minutes, reset time
/// in Unix seconds). As with a header, a window lacking a valid used percent or length is left out, and a reset time
/// that is not a positive number is dropped.
pub fn parse(body: []const u8, scratch: *[parse_scratch_bytes]u8) Windows {
    var fixed: std.heap.FixedBufferAllocator = .init(scratch);
    const parsed = std.json.parseFromSliceLeaky(Body, fixed.allocator(), body, .{ .ignore_unknown_fields = true }) catch return .{};
    const limit = parsed.rate_limit orelse return .{};
    return .{ .primary = windowOf(limit.primary_window), .secondary = windowOf(limit.secondary_window) };
}

fn windowOf(maybe: ?Window) ?protocol.UsageWindow {
    const window = maybe orelse return null;
    const used = window.used_percent orelse return null;
    if (!std.math.isFinite(used) or used < 0) return null;
    const seconds = window.limit_window_seconds orelse return null;
    if (seconds == 0) return null;
    return .{ .used_percent = used, .minutes = std.math.divCeil(u64, seconds, 60) catch unreachable, .reset_at = if (window.reset_at) |at| (if (at > 0) at else null) else null };
}

test "USG-1 a device-code endpoint's usage URL sits beside it, and no other endpoint has one" {
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/wham/usage", url(&buffer, "https://chatgpt.com/backend-api/codex/responses").?);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/backend-api/wham/usage", url(&buffer, "http://127.0.0.1:9/backend-api/codex/responses").?);
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/wham/usage", managedUrl("https://chatgpt.com/backend-api/codex/responses"));
    try std.testing.expect(url(&buffer, "https://api.openai.com/v1/responses") == null);
    var tiny: [8]u8 = undefined;
    try std.testing.expect(url(&tiny, "https://chatgpt.com/backend-api/codex/responses") == null);
}

var test_scratch: [parse_scratch_bytes]u8 = undefined;

test "USG-2 the usage body's main limit becomes the same windows the response headers carry" {
    const body =
        \\{"plan_type":"plus","rate_limit":{"allowed":true,"limit_reached":false,
        \\"primary_window":{"used_percent":2,"limit_window_seconds":18000,"reset_after_seconds":17820,"reset_at":1800017820},
        \\"secondary_window":{"used_percent":0,"limit_window_seconds":604800,"reset_after_seconds":604000,"reset_at":1800604000}},
        \\"credits":{"has_credits":false,"unlimited":false,"balance":null},"additional_rate_limits":[]}
    ;
    try std.testing.expectEqualDeep(Windows{
        .primary = .{ .used_percent = 2, .minutes = 300, .reset_at = 1800017820 },
        .secondary = .{ .used_percent = 0, .minutes = 10080, .reset_at = 1800604000 },
    }, parse(body, &test_scratch));
}

test "USG-3 a usage body without a readable main limit yields no windows, and a window without a valid share or length is left out" {
    const empty: Windows = .{};
    for ([_][]const u8{ "", "{", "[]", "{}", "{\"rate_limit\":null}", "{\"rate_limit\":{\"primary_window\":null,\"secondary_window\":null}}", "{\"rate_limit\":\"x\"}" }) |body| {
        try std.testing.expectEqualDeep(empty, parse(body, &test_scratch));
    }
    try std.testing.expectEqualDeep(empty, parse("{\"rate_limit\":{\"primary_window\":{\"used_percent\":-1,\"limit_window_seconds\":90},\"secondary_window\":{\"used_percent\":3,\"limit_window_seconds\":0}}}", &test_scratch));
    try std.testing.expectEqualDeep(Windows{ .primary = .{ .used_percent = 3, .minutes = 2, .reset_at = null } }, parse("{\"rate_limit\":{\"primary_window\":{\"used_percent\":3,\"limit_window_seconds\":90,\"reset_at\":0}}}", &test_scratch));
}

test "USG-4 an ask is due at most once a minute, and a reading is stale when missing, a minute old or from the future" {
    try std.testing.expect(askDue(null, 0));
    try std.testing.expect(!askDue(1000, 1000));
    try std.testing.expect(!askDue(1000, 1059));
    try std.testing.expect(askDue(1000, 1060));
    try std.testing.expect(askDue(1000, 10));
    try std.testing.expect(!askDue(0, 0));

    try std.testing.expect(stale(null, 1000));
    const reading: protocol.UsageReading = .{ .observed_at = 1000, .primary = .{ .used_percent = 2, .minutes = 300, .reset_at = null }, .secondary = null };
    try std.testing.expect(!stale(reading, 1000));
    try std.testing.expect(!stale(reading, 1059));
    try std.testing.expect(stale(reading, 1060));
    try std.testing.expect(stale(reading, 999));
}
