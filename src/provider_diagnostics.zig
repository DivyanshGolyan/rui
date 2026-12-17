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

pub fn answered(status: u16) diagnostic.Fact {
    if (status < 100 or status > 599) return .{ .effect = .answered };
    return .{ .cause = .{ .http = status }, .effect = .answered };
}
