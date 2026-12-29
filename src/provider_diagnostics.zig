const diagnostic = @import("diagnostic.zig");
const http = @import("http");

pub fn transport(cause: http.Cause) diagnostic.Cause {
    return .{ .transport = switch (cause) {
        .connect_timeout, .peer_silent, .inactive => .timeout,
        .untrusted_peer => .trust,
        .proxy_auth_required, .proxy_refused, .proxy_failed => .proxy,
        .resolve_failed, .connect_failed, .connection_lost, .reset_by_peer, .refused => .connection,
        else => .unknown,
    } };
}

pub fn policyCause(cause: http.Cause) policy.Cause {
    return switch (cause) {
        inline else => |tag| @field(policy.Cause, @tagName(tag)),
    };
}

comptime {
    for (@import("std").meta.fieldNames(policy.Cause)) |name| _ = @field(http.Cause, name);
}

pub fn answered(status: u16) diagnostic.Fact {
    if (status < 100 or status > 599) return .{ .effect = .answered };
    return .{ .cause = .{ .http = status }, .effect = .answered };
}

const policy = @import("transport_policy.zig");
const ErrorResponse = @import("error_response.zig").ErrorResponse;

pub fn transfer(end: http.End, status: ?u16, outcome: policy.TransferOutcome) diagnostic.Fact {
    const cause: diagnostic.Cause = switch (outcome) {
        .response_capture_failed => |failure| .{ .storage = if (failure == .scratch_exhausted) .capacity else .unavailable },
        .request_source_failed => .{ .storage = .unavailable },
        .transport_finished => |result| if (result.cause == .complete) return answered(result.http_status) else transport(end.cause),
    };
    const verified = if (status) |value| value >= 100 and value <= 599 else false;
    return .{ .cause = cause, .effect = if (verified) .answered else if (end.request_sent) .possible else .excluded, .status = if (verified) status else null };
}

pub fn refusalCause(reason: policy.Refusal) diagnostic.Cause {
    return .{ .provider = switch (reason) {
        .plan => .plan,
        .policy => .policy,
        .quota => .quota,
        .model_unavailable => .unavailable,
    } };
}

pub fn classify(fact: diagnostic.Fact, response: ErrorResponse) diagnostic.Fact {
    const cause = switch (response) {
        .quota => |quota| refusalCause(quota.refusal),
        .refusal => |reason| refusalCause(reason),
        .unreadable => diagnostic.Cause{ .storage = .unavailable },
        else => return fact,
    };
    return .{ .cause = cause, .effect = fact.effect, .status = if (fact.cause == .http) fact.cause.http else fact.status };
}

test "model transport facts distinguish unsent, possible, answered and classified response failures" {
    const testing = @import("std").testing;
    const timeout = try policy.outcome(.{ .cause = .connect_timeout, .status = null });
    for ([_]bool{ false, true }) |sent| {
        const fact = transfer(.{ .cause = .connect_timeout, .request_sent = sent }, null, timeout);
        try testing.expectEqualDeep(diagnostic.Fact{ .cause = .{ .transport = .timeout }, .effect = if (sent) .possible else .excluded }, fact);
    }
    const end: http.End = .{ .cause = .complete, .request_sent = true };
    const bad = transfer(end, 400, try policy.outcome(.{ .cause = .complete, .status = 400 }));
    try testing.expectEqualDeep(diagnostic.Fact{ .cause = .{ .http = 400 }, .effect = .answered }, bad);
    const quota = classify(answered(429), .{ .quota = .{ .refusal = .quota } });
    try testing.expectEqualDeep(diagnostic.Fact{ .cause = .{ .provider = .quota }, .effect = .answered, .status = 429 }, quota);
    const seal = transfer(end, 200, .{ .response_capture_failed = .seal_failed });
    try testing.expectEqualDeep(diagnostic.Fact{ .cause = .{ .storage = .unavailable }, .status = 200, .effect = .answered }, seal);
}
