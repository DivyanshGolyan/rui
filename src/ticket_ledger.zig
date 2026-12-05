const std = @import("std");

pub const Slot = enum { clipboard_paste };

/// What a request is, for the decisions made about it: whether a stale reply applies, and whether
/// a viewer that quiesces (for an upgrade) cancels it or waits for it.
pub const Class = enum {
    /// A read: a stale reply drops, and quiescence cancels a running one.
    read,
    /// A mutation: it always settles, so a stale reply settles and quiescence waits for it.
    mutation,
    /// A mutation the Host has committed: its reply applies even when stale.
    committed,
};

pub const Verdict = enum { apply, drop, settle_stale };

pub fn LedgerOf(comptime SlotType: type) type {
    return struct {
        pub const Ticket = struct { slot: SlotType, epoch: u64 };

        epochs: [std.enums.values(SlotType).len]u64 = @splat(0),

        pub fn issue(self: *const @This(), slot: SlotType) @This().Ticket {
            return .{ .slot = slot, .epoch = self.epochs[@backingInt(slot)] };
        }

        pub fn supersede(self: *@This(), slot: SlotType) void {
            self.epochs[@backingInt(slot)] +%= 1;
        }

        pub fn admit(self: *const @This(), ticket: @This().Ticket, class: Class) Verdict {
            if (ticket.epoch == self.epochs[@backingInt(ticket.slot)]) return .apply;
            return switch (class) {
                .read => .drop,
                .mutation => .settle_stale,
                .committed => .apply,
            };
        }
    };
}

pub const Ledger = LedgerOf(Slot);
pub const Ticket = Ledger.Ticket;

test "SUI-200 an answer is judged once by its class: stale reads drop, mutations settle, commits apply, over every slot, epoch relation and wrap" {
    try expectLedgerLaws(Slot);
    try expectLedgerLaws(enum { first, second, third });
}

fn expectLedgerLaws(comptime SlotType: type) !void {
    const LedgerType = LedgerOf(SlotType);
    const epochs = [_]u64{ 0, 1, 2, std.math.maxInt(u64) - 1, std.math.maxInt(u64) };
    for (std.enums.values(SlotType)) |slot| {
        for (epochs) |current| for (epochs) |stamped| for (std.enums.values(Class)) |class| {
            var ledger: LedgerType = .{};
            ledger.epochs[@backingInt(slot)] = current;
            const expected: Verdict = if (stamped == current or class == .committed)
                .apply
            else switch (class) {
                .read => .drop,
                .mutation => .settle_stale,
                .committed => unreachable,
            };
            try std.testing.expectEqual(expected, ledger.admit(.{ .slot = slot, .epoch = stamped }, class));
        };

        var ledger: LedgerType = .{};
        const first = ledger.issue(slot);
        try std.testing.expectEqual(Verdict.apply, ledger.admit(first, .read));
        ledger.supersede(slot);
        try std.testing.expectEqual(Verdict.drop, ledger.admit(first, .read));
        try std.testing.expectEqual(Verdict.settle_stale, ledger.admit(first, .mutation));
        try std.testing.expectEqual(Verdict.apply, ledger.admit(ledger.issue(slot), .read));
        ledger.epochs[@backingInt(slot)] = std.math.maxInt(u64);
        const last = ledger.issue(slot);
        ledger.supersede(slot);
        try std.testing.expectEqual(@as(u64, 0), ledger.issue(slot).epoch);
        try std.testing.expectEqual(Verdict.drop, ledger.admit(last, .read));
    }
}
