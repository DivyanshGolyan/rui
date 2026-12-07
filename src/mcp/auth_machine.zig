//! What the Host does about one MCP server's sign-in: which token a request
//! carries, when to refresh, and when only the person can help. Pure: the Host
//! shell feeds it what the record file and the server said and carries out the
//! one Effect `step` returns. The Host never starts a browser sign-in itself.
const std = @import("std");
const auth_record = @import("auth_record.zig");

/// Refresh this long before the server's stated expiry, so a request never
/// carries a token that expires on the way.
pub const refresh_margin_seconds: i64 = 60;

pub const Phase = enum {
    /// No record, or the person signed out: requests go without a token.
    signed_out,
    ready,
    /// This Host claimed a refresh and is waiting for its answer.
    refreshing,
    /// A token the server refused and no refresh can fix: only a new sign-in can.
    needs_sign_in,
};

/// Why the person must sign in again; shown to them.
pub const Reason = enum { none, refused, expired, more_scope };

pub const Slot = struct {
    phase: Phase = .signed_out,
    reason: Reason = .none,
    /// The record generation this Slot last read; a request carries its token.
    generation: u64 = 0,
    expires_at: i64 = 0,
    has_refresh_token: bool = false,
    /// The current token came from a refresh, so a refusal of it is not stale
    /// and refreshing again would loop.
    refreshed: bool = false,
};

/// The parts of a stored record the table reads.
pub const Loaded = struct {
    generation: u64,
    state: auth_record.State,
    expires_at: i64,
    has_refresh_token: bool,

    pub fn of(record: *const auth_record.Record) Loaded {
        return .{ .generation = record.generation, .state = record.state, .expires_at = record.expires_at, .has_refresh_token = record.refresh_token.len != 0 };
    }
};

pub const Event = union(enum) {
    /// The record file as read now; null when there is none.
    loaded: ?Loaded,
    /// The server answered 401 to a request that carried `generation`'s token.
    unauthorized: u64,
    /// The server answered 403 insufficient_scope to `generation`'s token.
    insufficient_scope: u64,
    /// The claimed refresh ended: the record as it now stands, or null when the
    /// server refused the refresh token (invalid_grant).
    refresh_ended: ?Loaded,
};

pub const Effect = enum {
    none,
    /// Claim a refresh in the record file (generation `slot.generation`), send it,
    /// and report `refresh_ended`.
    refresh,
};

/// What a request to the server carries now.
pub const Bearer = union(enum) {
    /// No sign-in: send without a token, and a 401 makes the server's needs known.
    none,
    /// Send the record's access token, noting `generation` for any refusal.
    token: u64,
    /// Hold the request until the refresh ends, or fail it with the sign-in text.
    hold,
    refused: Reason,
};

pub fn bearer(slot: *const Slot, now_seconds: i64) Bearer {
    return switch (slot.phase) {
        .signed_out => .none,
        .refreshing => .hold,
        .needs_sign_in => .{ .refused = slot.reason },
        .ready => if (due(slot, now_seconds)) (if (slot.has_refresh_token) .hold else .{ .refused = .expired }) else .{ .token = slot.generation },
    };
}

fn due(slot: *const Slot, now_seconds: i64) bool {
    return slot.expires_at != 0 and now_seconds >= slot.expires_at -| refresh_margin_seconds;
}

/// Moves `slot` on by `event` and says what the shell does next.
pub fn step(slot: *Slot, event: Event, now_seconds: i64) Effect {
    switch (event) {
        .loaded => |loaded| {
            const record = loaded orelse {
                slot.* = .{};
                return .none;
            };
            // Another Host's claim, or one a crash left: its tokens may still work,
            // and a new claim is refused, so keep serving them until they expire.
            if (record.state == .refresh_pending and slot.phase == .refreshing and slot.generation +| 1 == record.generation) return .none;
            if (record.generation == slot.generation and slot.phase != .signed_out) return refreshIfDue(slot, now_seconds);
            slot.* = .{
                .phase = if (record.state == .signed_out) .signed_out else .ready,
                .generation = record.generation,
                .expires_at = record.expires_at,
                .has_refresh_token = record.has_refresh_token,
            };
            return refreshIfDue(slot, now_seconds);
        },
        .unauthorized => |generation| {
            // A refusal of an older token: the next request carries the newer one.
            if (generation != slot.generation or slot.phase != .ready) return .none;
            if (slot.refreshed or !slot.has_refresh_token) return needsSignIn(slot, .refused);
            return claim(slot);
        },
        .insufficient_scope => |generation| {
            if (generation != slot.generation or slot.phase != .ready) return .none;
            return needsSignIn(slot, .more_scope);
        },
        .refresh_ended => |loaded| {
            if (slot.phase != .refreshing) return .none;
            const record = loaded orelse return needsSignIn(slot, .refused);
            if (record.state != .ready) return needsSignIn(slot, .refused);
            slot.* = .{
                .phase = .ready,
                .generation = record.generation,
                .expires_at = record.expires_at,
                .has_refresh_token = record.has_refresh_token,
                .refreshed = true,
            };
            return .none;
        },
    }
}

fn refreshIfDue(slot: *Slot, now_seconds: i64) Effect {
    if (slot.phase != .ready or !due(slot, now_seconds)) return .none;
    if (!slot.has_refresh_token) return needsSignIn(slot, .expired);
    return claim(slot);
}

fn claim(slot: *Slot) Effect {
    slot.phase = .refreshing;
    return .refresh;
}

fn needsSignIn(slot: *Slot, reason: Reason) Effect {
    slot.phase = .needs_sign_in;
    slot.reason = reason;
    return .none;
}

fn testLoaded(generation: u64, state: auth_record.State, expires_at: i64, has_refresh_token: bool) Loaded {
    return .{ .generation = generation, .state = state, .expires_at = expires_at, .has_refresh_token = has_refresh_token };
}

test "every phase answers every event by one table" {
    const ready = testLoaded(1, .ready, 1_000, true);
    const Case = struct { from: Slot, event: Event, at: i64 = 0, phase: Phase, effect: Effect = .none, reason: Reason = .none };
    const fresh: Slot = .{ .phase = .ready, .generation = 1, .expires_at = 1_000, .has_refresh_token = true };
    var refreshed = fresh;
    refreshed.refreshed = true;
    var no_refresh = fresh;
    no_refresh.has_refresh_token = false;
    var refreshing = fresh;
    refreshing.phase = .refreshing;
    var needs: Slot = fresh;
    needs.phase = .needs_sign_in;
    needs.reason = .refused;
    for ([_]Case{
        // Reading the file.
        .{ .from = .{}, .event = .{ .loaded = null }, .phase = .signed_out },
        .{ .from = fresh, .event = .{ .loaded = null }, .phase = .signed_out },
        .{ .from = .{}, .event = .{ .loaded = ready }, .phase = .ready },
        .{ .from = .{}, .event = .{ .loaded = ready }, .at = 940, .phase = .refreshing, .effect = .refresh },
        .{ .from = .{}, .event = .{ .loaded = testLoaded(1, .ready, 1_000, false) }, .at = 940, .phase = .needs_sign_in, .reason = .expired },
        .{ .from = .{}, .event = .{ .loaded = testLoaded(1, .refresh_pending, 1_000, true) }, .phase = .ready },
        .{ .from = .{}, .event = .{ .loaded = testLoaded(2, .signed_out, 0, false) }, .phase = .signed_out },
        .{ .from = needs, .event = .{ .loaded = testLoaded(1, .ready, 1_000, true) }, .phase = .needs_sign_in, .reason = .refused },
        .{ .from = needs, .event = .{ .loaded = testLoaded(2, .ready, 1_000, true) }, .phase = .ready },
        .{ .from = refreshing, .event = .{ .loaded = testLoaded(2, .refresh_pending, 1_000, true) }, .phase = .refreshing },
        .{ .from = refreshing, .event = .{ .loaded = testLoaded(3, .ready, 2_000, true) }, .phase = .ready },
        // A 401.
        .{ .from = fresh, .event = .{ .unauthorized = 1 }, .phase = .refreshing, .effect = .refresh },
        .{ .from = fresh, .event = .{ .unauthorized = 0 }, .phase = .ready },
        .{ .from = refreshed, .event = .{ .unauthorized = 1 }, .phase = .needs_sign_in, .reason = .refused },
        .{ .from = no_refresh, .event = .{ .unauthorized = 1 }, .phase = .needs_sign_in, .reason = .refused },
        .{ .from = refreshing, .event = .{ .unauthorized = 1 }, .phase = .refreshing },
        .{ .from = .{}, .event = .{ .unauthorized = 0 }, .phase = .signed_out },
        .{ .from = needs, .event = .{ .unauthorized = 1 }, .phase = .needs_sign_in, .reason = .refused },
        // A 403 asking for more scope.
        .{ .from = fresh, .event = .{ .insufficient_scope = 1 }, .phase = .needs_sign_in, .reason = .more_scope },
        .{ .from = fresh, .event = .{ .insufficient_scope = 0 }, .phase = .ready },
        .{ .from = refreshing, .event = .{ .insufficient_scope = 1 }, .phase = .refreshing },
        // The refresh's end.
        .{ .from = refreshing, .event = .{ .refresh_ended = testLoaded(3, .ready, 2_000, true) }, .phase = .ready },
        .{ .from = refreshing, .event = .{ .refresh_ended = null }, .phase = .needs_sign_in, .reason = .refused },
        .{ .from = refreshing, .event = .{ .refresh_ended = testLoaded(3, .signed_out, 0, false) }, .phase = .needs_sign_in, .reason = .refused },
        .{ .from = fresh, .event = .{ .refresh_ended = null }, .phase = .ready },
        .{ .from = .{}, .event = .{ .refresh_ended = ready }, .phase = .signed_out },
    }, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var slot = case.from;
        try std.testing.expectEqual(case.effect, step(&slot, case.event, case.at));
        try std.testing.expectEqual(case.phase, slot.phase);
        if (case.phase == .needs_sign_in) try std.testing.expectEqual(case.reason, slot.reason);
    }
}

test "a refreshed token refused again asks for sign-in instead of refreshing forever" {
    var slot: Slot = .{};
    _ = step(&slot, .{ .loaded = testLoaded(1, .ready, 0, true) }, 0);
    try std.testing.expectEqual(Bearer{ .token = 1 }, bearer(&slot, 0));
    try std.testing.expectEqual(Effect.refresh, step(&slot, .{ .unauthorized = 1 }, 0));
    try std.testing.expectEqual(Bearer.hold, bearer(&slot, 0));
    try std.testing.expectEqual(Effect.none, step(&slot, .{ .refresh_ended = testLoaded(3, .ready, 0, true) }, 0));
    try std.testing.expectEqual(Bearer{ .token = 3 }, bearer(&slot, 0));
    try std.testing.expectEqual(Effect.none, step(&slot, .{ .unauthorized = 3 }, 0));
    try std.testing.expectEqual(Bearer{ .refused = .refused }, bearer(&slot, 0));
    // Only a new sign-in, a newer record, brings it back.
    _ = step(&slot, .{ .loaded = testLoaded(4, .ready, 0, true) }, 0);
    try std.testing.expectEqual(Bearer{ .token = 4 }, bearer(&slot, 0));
}

test "a token near its expiry is held for a refresh, or refused when none can come" {
    var slot: Slot = .{ .phase = .ready, .generation = 1, .expires_at = 1_000, .has_refresh_token = true };
    try std.testing.expectEqual(Bearer{ .token = 1 }, bearer(&slot, 939));
    try std.testing.expectEqual(Bearer.hold, bearer(&slot, 940));
    slot.has_refresh_token = false;
    try std.testing.expectEqual(Bearer{ .refused = .expired }, bearer(&slot, 940));
    slot.expires_at = 0;
    try std.testing.expectEqual(Bearer{ .token = 1 }, bearer(&slot, std.math.maxInt(i64)));
    slot.expires_at = std.math.minInt(i64) + 1;
    try std.testing.expectEqual(Bearer{ .refused = .expired }, bearer(&slot, 0));
    try std.testing.expectEqual(Bearer.none, bearer(&Slot{}, 0));
}
