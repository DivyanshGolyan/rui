const std = @import("std");
const Kind = @import("submission_state.zig").Kind;
const MessageRejection = @import("protocol.zig").MessageRejection;

pub const Ended = union(enum) {
    absent,
    accepted: struct { kind: Kind, confirmed: bool, created: bool },
    rejected: struct { kind: Kind, first: bool, retry_gone: bool, unserved: bool },
    failed: struct { first_not_sent: bool, too_large: bool },
};

pub fn refusedWith(kind: Kind, first: bool, code: []const u8) Ended {
    return .{ .rejected = .{
        .kind = kind,
        .first = first,
        .retry_gone = std.mem.eql(u8, code, "retry_unavailable"),
        .unserved = std.mem.eql(u8, code, @tagName(MessageRejection.model_capability_unavailable)),
    } };
}

pub const Show = union(enum) {
    nothing,
    cleared,
    accepted: struct { attach: bool, confirmed: bool },
    first_rejected,
    retry_gone,
    rejection: enum { unserved, code },
    first_failure,
    too_large,
};

pub fn ended(end: Ended) Show {
    return switch (end) {
        .absent => .nothing,
        .accepted => |accepted| .{ .accepted = .{ .attach = accepted.created, .confirmed = accepted.confirmed and accepted.kind == .decision } },
        .rejected => |rejected| if (rejected.first)
            .first_rejected
        else if (rejected.kind == .session_retry and rejected.retry_gone)
            .retry_gone
        else
            .{ .rejection = if (rejected.kind == .message and rejected.unserved) .unserved else .code },
        .failed => |failed| if (failed.first_not_sent) .first_failure else if (failed.too_large) .too_large else .cleared,
    };
}

test "every way a send ends shows one answer" {
    const kinds = std.enums.values(Kind);
    try std.testing.expectEqual(Show.nothing, ended(.absent));
    for (kinds) |kind| for ([_]bool{ false, true }) |confirmed| for ([_]bool{ false, true }) |created| {
        try std.testing.expectEqual(Show{ .accepted = .{ .attach = created, .confirmed = confirmed and kind == .decision } }, ended(.{ .accepted = .{ .kind = kind, .confirmed = confirmed, .created = created } }));
    };
    for (kinds) |kind| for ([_]bool{ false, true }) |first| for ([_]bool{ false, true }) |retry_gone| for ([_]bool{ false, true }) |unserved| {
        errdefer std.debug.print("kind={s} first={} retry_gone={} unserved={}\n", .{ @tagName(kind), first, retry_gone, unserved });
        const want: Show = if (first)
            .first_rejected
        else if (kind == .session_retry and retry_gone)
            .retry_gone
        else if (kind == .message and unserved)
            .{ .rejection = .unserved }
        else
            .{ .rejection = .code };
        try std.testing.expectEqual(want, ended(.{ .rejected = .{ .kind = kind, .first = first, .retry_gone = retry_gone, .unserved = unserved } }));
    };
    for ([_]bool{ false, true }) |first_not_sent| for ([_]bool{ false, true }) |too_large| {
        const want: Show = if (first_not_sent) .first_failure else if (too_large) .too_large else .cleared;
        try std.testing.expectEqual(want, ended(.{ .failed = .{ .first_not_sent = first_not_sent, .too_large = too_large } }));
    };
}

test "a refused message names the unserved provider and a refused retry is dropped only for their own codes" {
    const Case = struct { code: []const u8, retry_gone: bool, unserved: bool };
    for ([_]Case{
        .{ .code = "retry_unavailable", .retry_gone = true, .unserved = false },
        .{ .code = "model_capability_unavailable", .retry_gone = false, .unserved = true },
        .{ .code = "invalid_request", .retry_gone = false, .unserved = false },
        .{ .code = "", .retry_gone = false, .unserved = false },
    }) |case| for (std.enums.values(Kind)) |kind| for ([_]bool{ false, true }) |first| {
        errdefer std.debug.print("code={s} kind={s} first={}\n", .{ case.code, @tagName(kind), first });
        const end = refusedWith(kind, first, case.code);
        try std.testing.expectEqual(Ended{ .rejected = .{ .kind = kind, .first = first, .retry_gone = case.retry_gone, .unserved = case.unserved } }, end);
    };
    try std.testing.expectEqual(Show{ .rejection = .unserved }, ended(refusedWith(.message, false, "model_capability_unavailable")));
    try std.testing.expectEqual(Show{ .rejection = .code }, ended(refusedWith(.decision, false, "model_capability_unavailable")));
}
