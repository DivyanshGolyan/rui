//! The composer's two draft banks: the one the person types into, and the message they submitted
//! that the chat has not taken yet. While that message is out on loan the composer admits no other.
const std = @import("std");

/// A submitted message: the bank that holds its bytes, how long it is, whether it was given as
/// literal text, and where the caret stood, so a reclaimed draft comes back as it was.
pub const Loan = struct { bank: u1, literal: bool, length: usize, cursor: usize };

pub const Error = error{ SubmissionChanged, NoSubmission };

pub const State = struct {
    typing: u1 = 0,
    serial: u64 = 0,
    loan: ?Loan = null,

    /// The bank the person types into.
    pub fn bank(self: State) u1 {
        return self.typing;
    }

    pub fn lent(self: State) bool {
        return self.loan != null;
    }

    /// Lends the typing bank's draft and moves typing to the other bank. Returns the loan's serial.
    pub fn lend(self: *State, literal: bool, length: usize, cursor: usize) u64 {
        std.debug.assert(self.loan == null);
        self.serial += 1;
        self.loan = .{ .bank = self.typing, .literal = literal, .length = length, .cursor = cursor };
        self.typing ^= 1;
        return self.serial;
    }

    /// The loan a serial names, refused once a later submission replaced it.
    pub fn held(self: State, serial: u64) Error!Loan {
        if (serial != self.serial) return error.SubmissionChanged;
        return self.loan orelse error.NoSubmission;
    }

    /// The chat took the message: the loan ends and typing stays where it is.
    pub fn release(self: *State, serial: u64) Error!Loan {
        const loan = try self.held(serial);
        self.loan = null;
        return loan;
    }

    /// The chat gave the message back: typing returns to its bank.
    pub fn reclaim(self: *State, serial: u64) Error!Loan {
        const loan = try self.held(serial);
        self.typing = loan.bank;
        self.loan = null;
        return loan;
    }
};

test "a draft loan moves typing, refuses a stale serial, and ends by release or reclaim" {
    const Ending = enum { release, reclaim };
    for (std.enums.values(Ending)) |ending| {
        var state: State = .{};
        try std.testing.expectError(error.NoSubmission, state.held(0));
        const serial = state.lend(false, 5, 3);
        try std.testing.expect(state.lent());
        try std.testing.expectEqual(@as(u1, 1), state.bank());
        try std.testing.expectError(error.SubmissionChanged, state.held(serial + 1));
        const loan = switch (ending) {
            .release => try state.release(serial),
            .reclaim => try state.reclaim(serial),
        };
        try std.testing.expectEqual(Loan{ .bank = 0, .literal = false, .length = 5, .cursor = 3 }, loan);
        try std.testing.expect(!state.lent());
        try std.testing.expectEqual(@as(u1, if (ending == .release) 1 else 0), state.bank());
        try std.testing.expectError(error.NoSubmission, state.held(serial));
        const next = state.lend(true, 2, 2);
        try std.testing.expectError(error.SubmissionChanged, state.release(serial));
        try std.testing.expectEqual(serial + 1, next);
    }
}
