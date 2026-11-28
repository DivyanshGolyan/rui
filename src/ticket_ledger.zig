const std = @import("std");

pub const Slot = enum { clipboard_paste };

pub const Class = enum {
    read,
    mutation,
    committed,
};

pub const Verdict = enum { apply, drop, settle_stale };

pub const Ticket = struct { slot: Slot, epoch: u64 };

pub const Ledger = struct {
    epochs: [std.enums.values(Slot).len]u64 = @splat(0),

    pub fn issue(self: *const Ledger, slot: Slot) Ticket {
        return .{ .slot = slot, .epoch = self.epochs[@backingInt(slot)] };
    }

    pub fn supersede(self: *Ledger, slot: Slot) void {
        self.epochs[@backingInt(slot)] +%= 1;
    }

    pub fn admit(self: *const Ledger, ticket: Ticket, class: Class) Verdict {
        if (ticket.epoch == self.epochs[@backingInt(ticket.slot)]) return .apply;
        return switch (class) {
            .read => .drop,
            .mutation => .settle_stale,
            .committed => .apply,
        };
    }
};

test "SUI-200 an answer is judged once by its class: stale reads drop, mutations settle, commits apply, over every slot, epoch relation and wrap" {
    const epochs = [_]u64{ 0, 1, 2, std.math.maxInt(u64) - 1, std.math.maxInt(u64) };
    for (std.enums.values(Slot)) |slot| {
        for (epochs) |current| for (epochs) |stamped| for (std.enums.values(Class)) |class| {
            var ledger: Ledger = .{};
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

        var ledger: Ledger = .{};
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
