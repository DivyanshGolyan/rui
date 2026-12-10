const std = @import("std");
const listing_start = @import("listing_start.zig");
const ListingSlot = @import("listing_slot.zig").ListingSlot;


pub const SlotClaim = struct { requested: bool, cancelled: bool };

pub const Step = union(enum) {
    wait,
    take_authentication: usize,
    take_refresh: usize,
    take_listing: ListingSlot,
    request_sign_in: usize,
    request_refresh: usize,
    request_listing_sign_in: ListingSlot,
    abandon_authentication: usize,
    abandon_refresh: usize,
};

const Claimant = union(enum) {
    authentication: usize,
    refresh: usize,
    listing: ListingSlot,

    fn rank(self: Claimant) u2 {
        return switch (self) {
            .authentication => 0,
            .refresh => 1,
            .listing => 2,
        };
    }
};

pub const Queue = struct {
    requested: ?Claimant = null,
    waiting: ?Waiting = null,

    const Waiting = struct { claimant: Claimant, cancelled: bool };

    pub fn offerAuthentication(self: *Queue, index: usize, claim: SlotClaim) void {
        self.offerSlot(.{ .authentication = index }, claim);
    }

    pub fn offerRefresh(self: *Queue, index: usize, claim: SlotClaim) void {
        self.offerSlot(.{ .refresh = index }, claim);
    }

    pub fn offerListing(self: *Queue, kind: ListingSlot, claim: listing_start.Auth) void {
        switch (claim) {
            .none => {},
            .waiting => self.offerWaiting(.{ .claimant = .{ .listing = kind }, .cancelled = false }),
            .requested => self.offerRequested(.{ .listing = kind }),
        }
    }

    fn offerSlot(self: *Queue, claimant: Claimant, claim: SlotClaim) void {
        if (claim.requested) return self.offerRequested(claimant);
        self.offerWaiting(.{ .claimant = claimant, .cancelled = claim.cancelled });
    }

    fn offerRequested(self: *Queue, claimant: Claimant) void {
        if (self.requested) |held| if (held.rank() <= claimant.rank()) return;
        self.requested = claimant;
    }

    fn offerWaiting(self: *Queue, waiting: Waiting) void {
        if (self.waiting) |held| if (held.claimant.rank() <= waiting.claimant.rank()) return;
        self.waiting = waiting;
    }

    pub fn step(self: Queue, worker_idle: bool) Step {
        if (self.requested) |claimant| return switch (claimant) {
            .authentication => |index| .{ .take_authentication = index },
            .refresh => |index| .{ .take_refresh = index },
            .listing => |kind| .{ .take_listing = kind },
        };
        if (!worker_idle) return .wait;
        const waiting = self.waiting orelse return .wait;
        return switch (waiting.claimant) {
            .authentication => |index| if (waiting.cancelled) .{ .abandon_authentication = index } else .{ .request_sign_in = index },
            .refresh => |index| if (waiting.cancelled) .{ .abandon_refresh = index } else .{ .request_refresh = index },
            .listing => |kind| .{ .request_listing_sign_in = kind },
        };
    }
};

test "credential work takes the requested job first, then starts the first waiting claim by kind" {
    const listing: ListingSlot = .ofConnection(0);
    const Offer = union(enum) {
        authentication: struct { usize, SlotClaim },
        refresh: struct { usize, SlotClaim },
        listing: struct { ListingSlot, listing_start.Auth },
    };
    const waiting: SlotClaim = .{ .requested = false, .cancelled = false };
    const cancelled: SlotClaim = .{ .requested = false, .cancelled = true };
    const requested: SlotClaim = .{ .requested = true, .cancelled = false };
    const requested_cancelled: SlotClaim = .{ .requested = true, .cancelled = true };
    const Row = struct { offers: []const Offer, idle: bool, step: Step };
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
        var queue: Queue = .{};
        for (row.offers) |offer| switch (offer) {
            .authentication => |value| queue.offerAuthentication(value[0], value[1]),
            .refresh => |value| queue.offerRefresh(value[0], value[1]),
            .listing => |value| queue.offerListing(value[0], value[1]),
        };
        try std.testing.expectEqualDeep(row.step, queue.step(row.idle));
    }
}
