const std = @import("std");
const auth_machine = @import("auth_machine.zig");
const auth_record = @import("auth_record.zig");
const grant = @import("../oauth/grant.zig");

pub const Delivery = union(enum) {
    unsent,
    unanswered,
    answered: grant.TokenError!grant.Tokens,

    pub fn afterError(err: anyerror) Delivery {
        return switch (err) {
            error.Interrupted, error.PollFailed => .unanswered,
            else => .unsent,
        };
    }

    pub fn cutShort(request_sent: bool) Delivery {
        return if (request_sent) .unanswered else .unsent;
    }
};

pub const Settlement = union(enum) {
    settle: auth_record.Event,
    report_current,
    refused,
};

pub fn settlement(delivery: Delivery) Settlement {
    const tokens = switch (delivery) {
        .unsent => return .{ .settle = .refresh_rolled_back },
        .unanswered => return .report_current,
        .answered => |answered| answered,
    } catch |err| return switch (err) {
        error.Unavailable => .{ .settle = .refresh_rolled_back },
        error.InvalidGrant, error.InvalidClient, error.Refused, error.InvalidAnswer, error.OutOfMemory => .refused,
    };
    return .{ .settle = .{ .refreshed = tokens } };
}

pub const Step = enum { claim, settle };

pub const Lost = enum { report_current, unknown };

pub fn afterRefusedChange(err: anyerror, step: Step) Lost {
    return switch (err) {
        error.Superseded, error.RefreshRequiresSignIn, error.SignedOut => .report_current,
        error.NotSignedIn => switch (step) {
            .claim => .unknown,
            .settle => .report_current,
        },
        else => .unknown,
    };
}

pub fn ended(event: auth_record.Event, loaded: auth_machine.Loaded) auth_machine.Ended {
    return switch (event) {
        .refreshed => .{ .refreshed = loaded },
        .refresh_claimed, .refresh_rolled_back, .signed_in, .signed_out, .scope_requested => .{ .unsent = loaded },
    };
}

test "a refresh settles by what reached the token endpoint and what it answered" {
    const tokens: grant.Tokens = .{ .access_token = "access.two", .refresh_token = null, .expires_in = 60, .scope = null };
    const Want = union(enum) { rolled_back, refreshed, report_current, refused };
    const Row = struct { delivery: Delivery, want: Want };
    const rows = [_]Row{
        .{ .delivery = .unsent, .want = .rolled_back },
        .{ .delivery = .unanswered, .want = .report_current },
        .{ .delivery = .{ .answered = tokens }, .want = .refreshed },
        .{ .delivery = .{ .answered = error.Unavailable }, .want = .rolled_back },
        .{ .delivery = .{ .answered = error.InvalidGrant }, .want = .refused },
        .{ .delivery = .{ .answered = error.InvalidClient }, .want = .refused },
        .{ .delivery = .{ .answered = error.Refused }, .want = .refused },
        .{ .delivery = .{ .answered = error.InvalidAnswer }, .want = .refused },
        .{ .delivery = .{ .answered = error.OutOfMemory }, .want = .refused },
    };
    for (rows, 0..) |row, at| {
        errdefer std.debug.print("row {d}\n", .{at});
        const got = settlement(row.delivery);
        switch (row.want) {
            .rolled_back => try std.testing.expectEqual(auth_record.Event.refresh_rolled_back, got.settle),
            .refreshed => try std.testing.expectEqualStrings("access.two", got.settle.refreshed.access_token),
            .report_current => try std.testing.expectEqual(Settlement.report_current, got),
            .refused => try std.testing.expectEqual(Settlement.refused, got),
        }
    }
}

test "a request that may have reached the server is unanswered, never unsent" {
    const Row = struct { err: anyerror, delivery: std.meta.Tag(Delivery) };
    for ([_]Row{
        .{ .err = error.Interrupted, .delivery = .unanswered },
        .{ .err = error.PollFailed, .delivery = .unanswered },
        .{ .err = error.ConnectionRefused, .delivery = .unsent },
        .{ .err = error.OutOfMemory, .delivery = .unsent },
        .{ .err = error.UnknownHostName, .delivery = .unsent },
    }) |row| try std.testing.expectEqual(row.delivery, std.meta.activeTag(Delivery.afterError(row.err)));
    try std.testing.expectEqual(Delivery.unanswered, Delivery.cutShort(true));
    try std.testing.expectEqual(Delivery.unsent, Delivery.cutShort(false));
}

test "a refused change reports the record another writer left, and anything else is unknown" {
    const Row = struct { err: anyerror, claim: Lost, settle: Lost };
    for ([_]Row{
        .{ .err = error.Superseded, .claim = .report_current, .settle = .report_current },
        .{ .err = error.RefreshRequiresSignIn, .claim = .report_current, .settle = .report_current },
        .{ .err = error.SignedOut, .claim = .report_current, .settle = .report_current },
        .{ .err = error.NotSignedIn, .claim = .unknown, .settle = .report_current },
        .{ .err = error.InvalidRecord, .claim = .unknown, .settle = .unknown },
        .{ .err = error.GenerationExhausted, .claim = .unknown, .settle = .unknown },
        .{ .err = error.AccessDenied, .claim = .unknown, .settle = .unknown },
    }) |row| {
        try std.testing.expectEqual(row.claim, afterRefusedChange(row.err, .claim));
        try std.testing.expectEqual(row.settle, afterRefusedChange(row.err, .settle));
    }
}

test "only a refreshed settlement ends refreshed" {
    const loaded: auth_machine.Loaded = .{ .generation = 3, .state = .ready, .expires_at = 60, .has_refresh_token = true, .refreshed = true };
    const tokens: grant.Tokens = .{ .access_token = "a", .refresh_token = null, .expires_in = null, .scope = null };
    try std.testing.expectEqual(auth_machine.Ended{ .refreshed = loaded }, ended(.{ .refreshed = tokens }, loaded));
    for ([_]auth_record.Event{ .refresh_rolled_back, .refresh_claimed, .signed_out, .{ .signed_in = tokens } }) |event|
        try std.testing.expectEqual(auth_machine.Ended{ .unsent = loaded }, ended(event, loaded));
}
