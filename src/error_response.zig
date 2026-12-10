const std = @import("std");
const codec_abi = @import("codec_abi.zig");
const connection = @import("connection.zig");
const transport_policy = @import("transport_policy.zig");

pub const CredentialRefusal = enum { key_rejected, sign_in_required };

pub const ErrorResponse = union(enum) { ordinary, context_overflow, effort_change_refused, quota: transport_policy.Quota, refusal: transport_policy.Refusal, credential: CredentialRefusal, unreadable: anyerror };

pub const Body = struct {
    status: u16,
    bytes: []const u8,
    rules: []const connection.RefusalRule,
    effort_change_refused: bool,
    found: *const codec_abi.ErrorBody,
};

pub const Verdict = struct { response: ErrorResponse, refusal: ?transport_policy.Refusal };

pub fn errorStatus(status: u16) bool {
    return status >= 400 and status < 600;
}

pub fn judge(body: Body) Verdict {
    const found = body.found;
    if (configured(body.rules, body.status, body.bytes)) |response| return .{
        .response = response,
        .refusal = if (response == .refusal) response.refusal else found.refusal,
    };
    if (body.effort_change_refused) return .{ .response = .effort_change_refused, .refusal = found.refusal };
    if (body.status == 429) if (found.refusal) |refusal| if (transport_policy.Quota.admits(refusal))
        return .{ .response = .{ .quota = .{ .refusal = refusal, .resets_at = found.resets_at } }, .refusal = refusal };
    if (found.context_overflow) return .{ .response = .context_overflow, .refusal = found.refusal };
    const refusal = found.refusal orelse return .{ .response = .ordinary, .refusal = null };
    return .{ .response = .{ .refusal = refusal }, .refusal = refusal };
}

fn configured(rules: []const connection.RefusalRule, status: u16, bytes: []const u8) ?ErrorResponse {
    for (rules) |rule| {
        if (rule.status != status or std.mem.indexOf(u8, bytes, rule.body_contains) == null) continue;
        return switch (rule.means) {
            .sign_in_required => .{ .credential = .sign_in_required },
            .key_rejected => .{ .credential = .key_rejected },
            .refused_for_access => .{ .refusal = .model_unavailable },
        };
    }
    return null;
}

test "only a 4xx or 5xx status is an error response" {
    for ([_]struct { u16, bool }{ .{ 0, false }, .{ 200, false }, .{ 304, false }, .{ 399, false }, .{ 400, true }, .{ 429, true }, .{ 599, true }, .{ 600, false }, .{ 65535, false } }) |row|
        try std.testing.expectEqual(row[1], errorStatus(row[0]));
}

test "an error response is a configured rule, then a refused effort change, a 429 quota, a context overflow, the body's refusal, or ordinary" {
    const rules = [_]connection.RefusalRule{
        .{ .status = 403, .body_contains = "budget", .means = .key_rejected },
        .{ .status = 403, .body_contains = "not allowed", .means = .refused_for_access },
        .{ .status = 401, .body_contains = "expired", .means = .sign_in_required },
        .{ .status = 403, .body_contains = "budget", .means = .sign_in_required },
    };
    const Found = struct { refusal: ?transport_policy.Refusal = null, overflow: bool = false, resets_at: ?u64 = null };
    const Row = struct { status: u16, bytes: []const u8 = "{}", effort: bool = false, found: Found = .{}, response: ErrorResponse, refusal: ?transport_policy.Refusal };
    const rows = [_]Row{
        .{ .status = 400, .response = .ordinary, .refusal = null },
        .{ .status = 503, .found = .{ .refusal = .model_unavailable }, .response = .{ .refusal = .model_unavailable }, .refusal = .model_unavailable },
        .{ .status = 403, .found = .{ .refusal = .policy }, .response = .{ .refusal = .policy }, .refusal = .policy },
        .{ .status = 403, .bytes = "budget gone", .found = .{ .refusal = .policy }, .response = .{ .credential = .key_rejected }, .refusal = .policy },
        .{ .status = 403, .bytes = "budget not allowed", .response = .{ .credential = .key_rejected }, .refusal = null },
        .{ .status = 403, .bytes = "not allowed", .found = .{ .refusal = .quota }, .response = .{ .refusal = .model_unavailable }, .refusal = .model_unavailable },
        .{ .status = 401, .bytes = "token expired", .effort = true, .response = .{ .credential = .sign_in_required }, .refusal = null },
        .{ .status = 429, .bytes = "budget", .found = .{ .refusal = .quota }, .response = .{ .quota = .{ .refusal = .quota } }, .refusal = .quota },
        .{ .status = 403, .bytes = "forbidden", .response = .ordinary, .refusal = null },
        .{ .status = 400, .effort = true, .found = .{ .refusal = .policy, .overflow = true }, .response = .effort_change_refused, .refusal = .policy },
        .{ .status = 429, .effort = true, .found = .{ .refusal = .quota }, .response = .effort_change_refused, .refusal = .quota },
        .{ .status = 429, .found = .{ .refusal = .quota, .resets_at = 9 }, .response = .{ .quota = .{ .refusal = .quota, .resets_at = 9 } }, .refusal = .quota },
        .{ .status = 429, .found = .{ .refusal = .plan, .overflow = true }, .response = .{ .quota = .{ .refusal = .plan } }, .refusal = .plan },
        .{ .status = 429, .found = .{ .refusal = .policy }, .response = .{ .refusal = .policy }, .refusal = .policy },
        .{ .status = 429, .response = .ordinary, .refusal = null },
        .{ .status = 403, .found = .{ .refusal = .quota }, .response = .{ .refusal = .quota }, .refusal = .quota },
        .{ .status = 503, .found = .{ .refusal = .plan }, .response = .{ .refusal = .plan }, .refusal = .plan },
        .{ .status = 428, .found = .{ .refusal = .quota }, .response = .{ .refusal = .quota }, .refusal = .quota },
        .{ .status = 400, .found = .{ .overflow = true }, .response = .context_overflow, .refusal = null },
        .{ .status = 400, .found = .{ .refusal = .policy, .overflow = true }, .response = .context_overflow, .refusal = .policy },
    };
    for (rows, 0..) |row, at| {
        errdefer std.debug.print("row {d}\n", .{at});
        const found: codec_abi.ErrorBody = .{ .context_overflow = row.found.overflow, .refusal = row.found.refusal, .resets_at = row.found.resets_at, .report = .{ .code = null, .message = null } };
        const verdict = judge(.{ .status = row.status, .bytes = row.bytes, .rules = &rules, .effort_change_refused = row.effort, .found = &found });
        try std.testing.expectEqual(row.response, verdict.response);
        try std.testing.expectEqual(row.refusal, verdict.refusal);
    }
}
