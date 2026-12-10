const std = @import("std");

pub fn settlesLater(err: anyerror, past_deadline: bool) bool {
    if (err == error.Cancelled) return true;
    return past_deadline and (err == error.TransferInactive or err == error.ResponseInactive);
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
