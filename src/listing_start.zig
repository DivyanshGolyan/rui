const std = @import("std");

pub const Auth = enum { none, waiting, requested };

pub const Start = enum { skip, wait_for_lease, start };

pub const Slot = struct {
    in_flight: bool,
    auth: Auth,

    pub fn idle(self: Slot) bool {
        return !self.in_flight and self.auth == .none;
    }
};

pub const Usage = struct {
    slot: Slot,
    endpoint_known: bool,
    stale: bool,
    leased: bool,
};

pub fn usageRead(usage: Usage) Start {
    if (!usage.slot.idle()) return .skip;
    if (!usage.endpoint_known or !usage.stale) return .skip;
    return if (usage.leased) .wait_for_lease else .start;
}

test "a usage read starts only on an idle slot with a known endpoint and a stale reading, and a leased credential waits" {
    const ready: Usage = .{ .slot = .{ .in_flight = false, .auth = .none }, .endpoint_known = true, .stale = true, .leased = false };
    const Row = struct { usage: Usage, want: Start };
    const rows = [_]Row{
        .{ .usage = ready, .want = .start },
        .{ .usage = .{ .slot = ready.slot, .endpoint_known = true, .stale = true, .leased = true }, .want = .wait_for_lease },
        .{ .usage = .{ .slot = .{ .in_flight = true, .auth = .none }, .endpoint_known = true, .stale = true, .leased = false }, .want = .skip },
        .{ .usage = .{ .slot = .{ .in_flight = false, .auth = .waiting }, .endpoint_known = true, .stale = true, .leased = false }, .want = .skip },
        .{ .usage = .{ .slot = .{ .in_flight = false, .auth = .requested }, .endpoint_known = true, .stale = true, .leased = true }, .want = .skip },
        .{ .usage = .{ .slot = ready.slot, .endpoint_known = false, .stale = true, .leased = false }, .want = .skip },
        .{ .usage = .{ .slot = ready.slot, .endpoint_known = true, .stale = false, .leased = false }, .want = .skip },
        .{ .usage = .{ .slot = ready.slot, .endpoint_known = false, .stale = false, .leased = true }, .want = .skip },
    };
    for (rows) |row| try std.testing.expectEqual(row.want, usageRead(row.usage));
    const Idle = struct { slot: Slot, want: bool };
    const slots = [_]Idle{
        .{ .slot = .{ .in_flight = false, .auth = .none }, .want = true },
        .{ .slot = .{ .in_flight = false, .auth = .waiting }, .want = false },
        .{ .slot = .{ .in_flight = false, .auth = .requested }, .want = false },
        .{ .slot = .{ .in_flight = true, .auth = .none }, .want = false },
        .{ .slot = .{ .in_flight = true, .auth = .waiting }, .want = false },
        .{ .slot = .{ .in_flight = true, .auth = .requested }, .want = false },
    };
    for (slots) |row| try std.testing.expectEqual(row.want, row.slot.idle());
}
