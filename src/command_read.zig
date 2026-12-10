const std = @import("std");
const mutation_answer = @import("mutation_answer.zig");

pub fn settlesLater(err: anyerror, past_deadline: bool) bool {
    if (err == error.Cancelled) return true;
    return past_deadline and (err == error.TransferInactive or err == error.ResponseInactive);
}

pub fn hostAway(failure: mutation_answer.ReadFailure, host_unavailable_body: bool) bool {
    return switch (failure.status) {
        503 => host_unavailable_body,
        409 => failure.diagnostic.code.eql("host_instance_changed"),
        else => false,
    };
}

test "a failed command read settles the wait as later when cancelled or when it went quiet past the deadline, and otherwise fails" {
    const Row = struct { err: anyerror, past: bool, want: bool };
    for ([_]Row{
        .{ .err = error.Cancelled, .past = false, .want = true },
        .{ .err = error.Cancelled, .past = true, .want = true },
        .{ .err = error.TransferInactive, .past = true, .want = true },
        .{ .err = error.ResponseInactive, .past = true, .want = true },
        .{ .err = error.TransferInactive, .past = false, .want = false },
        .{ .err = error.ResponseInactive, .past = false, .want = false },
        .{ .err = error.ConnectionRefused, .past = true, .want = false },
        .{ .err = error.InvalidResponse, .past = false, .want = false },
    }) |row| try std.testing.expectEqual(row.want, settlesLater(row.err, row.past));
}

test "a refused command read leaves the wait to the link only for a valid Host-unavailable 503 or a 409 instance change" {
    const Row = struct { status: u16, code: []const u8, body: bool, want: bool };
    for ([_]Row{
        .{ .status = 503, .code = "dispatch_fenced", .body = true, .want = true },
        .{ .status = 503, .code = "dispatch_fenced", .body = false, .want = false },
        .{ .status = 409, .code = "host_instance_changed", .body = false, .want = true },
        .{ .status = 409, .code = "host_instance_changed", .body = true, .want = true },
        .{ .status = 409, .code = "wrong_store_identity", .body = true, .want = false },
        .{ .status = 400, .code = "host_instance_changed", .body = true, .want = false },
        .{ .status = 500, .code = "canonical_store_failure", .body = true, .want = false },
    }) |row| {
        var failure: mutation_answer.ReadFailure = .{ .status = row.status, .diagnostic = .{ .type = .{}, .code = .{} } };
        try failure.diagnostic.code.set(row.code);
        try std.testing.expectEqual(row.want, hostAway(failure, row.body));
    }
}
