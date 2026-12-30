const std = @import("std");

pub const Handle = struct { generation: u64, serial: u64 };
pub const Loan = struct { bank: u1, length: usize, cursor: usize };

pub const Error = error{ SubmissionChanged, NoSubmission };

pub const State = struct {
    generation: u64 = 0,
    typing: u1 = 0,
    serial: u64 = 0,
    loan: ?Loan = null,

    pub fn bank(self: State) u1 {
        return self.typing;
    }

    pub fn lent(self: State) bool {
        return self.loan != null;
    }

    pub fn lend(self: *State, length: usize, cursor: usize) Handle {
        std.debug.assert(self.loan == null);
        self.serial += 1;
        self.loan = .{ .bank = self.typing, .length = length, .cursor = cursor };
        self.typing ^= 1;
        return .{ .generation = self.generation, .serial = self.serial };
    }

    pub fn held(self: State, handle: Handle) Error!Loan {
        if (handle.generation != self.generation or handle.serial != self.serial) return error.SubmissionChanged;
        return self.loan orelse error.NoSubmission;
    }

    pub fn release(self: *State, handle: Handle) Error!Loan {
        const loan = try self.held(handle);
        self.loan = null;
        return loan;
    }

    pub fn reclaim(self: *State, handle: Handle) Error!Loan {
        const loan = try self.held(handle);
        self.typing = loan.bank;
        self.loan = null;
        return loan;
    }
};

test "a draft loan moves typing, refuses a stale serial, and ends by release or reclaim" {
    const Ending = enum { release, reclaim };
    for (std.enums.values(Ending)) |ending| {
        var state: State = .{};
        try std.testing.expectError(error.NoSubmission, state.held(.{ .generation = 0, .serial = 0 }));
        const handle = state.lend(5, 3);
        try std.testing.expect(state.lent());
        try std.testing.expectEqual(@as(u1, 1), state.bank());
        try std.testing.expectError(error.SubmissionChanged, state.held(.{ .generation = handle.generation, .serial = handle.serial + 1 }));
        const loan = switch (ending) {
            .release => try state.release(handle),
            .reclaim => try state.reclaim(handle),
        };
        try std.testing.expectEqual(Loan{ .bank = 0, .length = 5, .cursor = 3 }, loan);
        try std.testing.expect(!state.lent());
        try std.testing.expectEqual(@as(u1, if (ending == .release) 1 else 0), state.bank());
        try std.testing.expectError(error.NoSubmission, state.held(handle));
        const next = state.lend(2, 2);
        try std.testing.expectError(error.SubmissionChanged, state.release(handle));
        try std.testing.expectEqual(handle.serial + 1, next.serial);
    }
}
