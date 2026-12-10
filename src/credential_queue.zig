const std = @import("std");
const listing_start = @import("listing_start.zig");
const ListingSlot = @import("listing_slot.zig").ListingSlot;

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

        fn Slot(comptime Handle: type) type {
            return struct { handle: Handle, cancelled: bool };
        }

        const Claimant = union(enum) {
            authentication: Slot(Authentication),
            refresh: Slot(Refresh),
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

        pub fn offerListing(self: *Self, kind: ListingSlot, claim: listing_start.Auth) void {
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
        listing: struct { ListingSlot, listing_start.Auth },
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
