const std = @import("std");
const ListingSlot = @import("listing_slot.zig").ListingSlot;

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

pub const SlotClaim = struct { requested: bool, cancelled: bool };

pub fn Queue(comptime Authentication: type, comptime Refresh: type) type {
    return struct {
        requested: ?Claimant = null,
        waiting: ?Claimant = null,

        const Self = @This();

        pub const Step = union(enum) {
            wait,
            take_authentication: Authentication,
            take_refresh: Refresh,
            take_listing: ListingSlot,
            request_sign_in: Authentication,
            request_refresh: Refresh,
            request_listing_sign_in: ListingSlot,
            abandon_authentication: Authentication,
            abandon_refresh: Refresh,
        };

        fn Held(comptime Handle: type) type {
            return struct { handle: Handle, cancelled: bool };
        }

        const Claimant = union(enum) {
            authentication: Held(Authentication),
            refresh: Held(Refresh),
            listing: ListingSlot,

            fn rank(self: Claimant) u2 {
                return switch (self) {
                    .authentication => 0,
                    .refresh => 1,
                    .listing => 2,
                };
            }
        };

        pub fn offerAuthentication(self: *Self, handle: Authentication, claim: SlotClaim) void {
            self.offer(.{ .authentication = .{ .handle = handle, .cancelled = claim.cancelled } }, claim.requested);
        }

        pub fn offerRefresh(self: *Self, handle: Refresh, claim: SlotClaim) void {
            self.offer(.{ .refresh = .{ .handle = handle, .cancelled = claim.cancelled } }, claim.requested);
        }

        pub fn offerListing(self: *Self, kind: ListingSlot, claim: Auth) void {
            switch (claim) {
                .none => {},
                .waiting => self.offer(.{ .listing = kind }, false),
                .requested => self.offer(.{ .listing = kind }, true),
            }
        }

        fn offer(self: *Self, claimant: Claimant, requested: bool) void {
            const held = if (requested) &self.requested else &self.waiting;
            if (held.*) |first| if (first.rank() <= claimant.rank()) return;
            held.* = claimant;
        }

        pub fn step(self: Self, worker_idle: bool) Step {
            if (self.requested) |claimant| return switch (claimant) {
                .authentication => |slot| .{ .take_authentication = slot.handle },
                .refresh => |slot| .{ .take_refresh = slot.handle },
                .listing => |kind| .{ .take_listing = kind },
            };
            if (!worker_idle) return .wait;
            return switch (self.waiting orelse return .wait) {
                .authentication => |slot| if (slot.cancelled) .{ .abandon_authentication = slot.handle } else .{ .request_sign_in = slot.handle },
                .refresh => |slot| if (slot.cancelled) .{ .abandon_refresh = slot.handle } else .{ .request_refresh = slot.handle },
                .listing => |kind| .{ .request_listing_sign_in = kind },
            };
        }
    };
}

test "credential work takes the requested job first, then starts the first waiting claim by kind" {
    const listing: ListingSlot = .ofConnection(0);
    const Offer = union(enum) {
        authentication: struct { usize, SlotClaim },
        refresh: struct { u32, SlotClaim },
        listing: struct { ListingSlot, Auth },
    };
    const waiting: SlotClaim = .{ .requested = false, .cancelled = false };
    const cancelled: SlotClaim = .{ .requested = false, .cancelled = true };
    const requested: SlotClaim = .{ .requested = true, .cancelled = false };
    const requested_cancelled: SlotClaim = .{ .requested = true, .cancelled = true };
    const Slots = Queue(usize, u32);
    const Row = struct { offers: []const Offer, idle: bool, step: Slots.Step };
    const rows = [_]Row{
        .{ .offers = &.{}, .idle = true, .step = .wait },
        .{ .offers = &.{}, .idle = false, .step = .wait },
        .{ .offers = &.{.{ .listing = .{ listing, .none } }}, .idle = true, .step = .wait },
        .{ .offers = &.{.{ .authentication = .{ 3, waiting } }}, .idle = true, .step = .{ .request_sign_in = 3 } },
        .{ .offers = &.{.{ .authentication = .{ 3, waiting } }}, .idle = false, .step = .wait },
        .{ .offers = &.{.{ .authentication = .{ 3, cancelled } }}, .idle = true, .step = .{ .abandon_authentication = 3 } },
        .{ .offers = &.{.{ .authentication = .{ 3, cancelled } }}, .idle = false, .step = .wait },
        .{ .offers = &.{.{ .authentication = .{ 3, requested } }}, .idle = false, .step = .{ .take_authentication = 3 } },
        .{ .offers = &.{.{ .authentication = .{ 3, requested_cancelled } }}, .idle = true, .step = .{ .take_authentication = 3 } },
        .{ .offers = &.{.{ .refresh = .{ 4, waiting } }}, .idle = true, .step = .{ .request_refresh = 4 } },
        .{ .offers = &.{.{ .refresh = .{ 4, cancelled } }}, .idle = true, .step = .{ .abandon_refresh = 4 } },
        .{ .offers = &.{.{ .refresh = .{ 4, requested } }}, .idle = false, .step = .{ .take_refresh = 4 } },
        .{ .offers = &.{.{ .listing = .{ listing, .waiting } }}, .idle = true, .step = .{ .request_listing_sign_in = listing } },
        .{ .offers = &.{.{ .listing = .{ listing, .waiting } }}, .idle = false, .step = .wait },
        .{ .offers = &.{.{ .listing = .{ listing, .requested } }}, .idle = false, .step = .{ .take_listing = listing } },
        .{ .offers = &.{ .{ .authentication = .{ 1, waiting } }, .{ .authentication = .{ 2, waiting } } }, .idle = true, .step = .{ .request_sign_in = 1 } },
        .{ .offers = &.{ .{ .authentication = .{ 1, waiting } }, .{ .authentication = .{ 2, requested } } }, .idle = true, .step = .{ .take_authentication = 2 } },
        .{ .offers = &.{ .{ .authentication = .{ 1, requested } }, .{ .authentication = .{ 2, requested } } }, .idle = true, .step = .{ .take_authentication = 1 } },
        .{ .offers = &.{ .{ .listing = .{ listing, .waiting } }, .{ .refresh = .{ 4, waiting } }, .{ .authentication = .{ 3, waiting } } }, .idle = true, .step = .{ .request_sign_in = 3 } },
        .{ .offers = &.{ .{ .listing = .{ listing, .waiting } }, .{ .refresh = .{ 4, cancelled } } }, .idle = true, .step = .{ .abandon_refresh = 4 } },
        .{ .offers = &.{ .{ .authentication = .{ 3, waiting } }, .{ .listing = .{ listing, .requested } } }, .idle = true, .step = .{ .take_listing = listing } },
        .{ .offers = &.{ .{ .listing = .{ listing, .requested } }, .{ .refresh = .{ 4, requested } } }, .idle = true, .step = .{ .take_refresh = 4 } },
        .{ .offers = &.{ .{ .refresh = .{ 4, requested } }, .{ .authentication = .{ 3, requested } } }, .idle = true, .step = .{ .take_authentication = 3 } },
        .{ .offers = &.{ .{ .listing = .{ .catalog, .waiting } }, .{ .listing = .{ listing, .waiting } } }, .idle = true, .step = .{ .request_listing_sign_in = .catalog } },
    };
    for (rows) |row| {
        var queue: Slots = .{};
        for (row.offers) |offer| switch (offer) {
            .authentication => |value| queue.offerAuthentication(value[0], value[1]),
            .refresh => |value| queue.offerRefresh(value[0], value[1]),
            .listing => |value| queue.offerListing(value[0], value[1]),
        };
        try std.testing.expectEqualDeep(row.step, queue.step(row.idle));
    }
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
