//! What the Host does about one MCP server's sign-in: which token a request
//! carries, when to refresh, and when only the person can help. Pure: the Host
//! shell reads the record file before each request (`loaded`), reports what the
//! server and a refresh said, and carries out the one Effect `step` returns.
//! The record owns every fact Hosts must agree on (generation, a claim in flight,
//! whether the token came from a refresh); a Slot only caches it. The Host never
//! starts a browser sign-in itself.
const std = @import("std");
const auth_record = @import("auth_record.zig");

/// Claim a refresh this long before the server's stated expiry, so a request
/// rarely carries a token that expires on the way.
pub const refresh_margin_seconds: i64 = 60;

pub const Phase = enum {
    /// No record, or the person signed out: requests go without a token.
    signed_out,
    ready,
    /// A refresh claim is out, this Host's or another's: the old token still works
    /// until it expires.
    claimed,
    /// The server refused a token no refresh can fix: only a new sign-in can.
    needs_sign_in,
};

/// Why the person must sign in again; shown to them.
pub const Reason = enum { none, refused, expired, more_scope };

pub const Slot = struct {
    phase: Phase = .signed_out,
    reason: Reason = .none,
    /// The record generation last read; a request carries its token.
    generation: u64 = 0,
    expires_at: i64 = 0,
    has_refresh_token: bool = false,
    refreshed: bool = false,
    /// The claim in `claimed` is this Host's, so its answer comes as `refresh_ended`.
    own_claim: bool = false,
};

/// The parts of a stored record the table reads.
pub const Loaded = struct {
    generation: u64,
    state: auth_record.State,
    expires_at: i64,
    has_refresh_token: bool,
    refreshed: bool,

    pub fn of(record: *const auth_record.Record) Loaded {
        return .{ .generation = record.generation, .state = record.state, .expires_at = record.expires_at, .has_refresh_token = record.refresh_token.len != 0, .refreshed = record.refreshed };
    }
};

pub const Ended = union(enum) {
    /// The refresh answered and the record now holds the new tokens.
    refreshed: Loaded,
    /// The refresh never reached the server (rolled back), or the claim itself was
    /// refused: the record as it now stands.
    unsent: Loaded,
    /// The server refused the refresh token (invalid_grant).
    refused,
    /// The record file could not be read or written: what happened is unknown here,
    /// and the next read of the file says.
    unknown,
};

pub const Event = union(enum) {
    /// The record file as read now; null when there is none.
    loaded: ?Loaded,
    /// The server answered 401 to a request that carried `generation`'s token.
    unauthorized: u64,
    /// The server answered 403 insufficient_scope to `generation`'s token.
    insufficient_scope: u64,
    /// This Host's refresh claim ended.
    refresh_ended: Ended,
};

pub const Effect = enum {
    none,
    /// Claim a refresh of generation `slot.generation` in the record file, send it,
    /// and report `refresh_ended`.
    refresh,
};

/// What a request to the server carries now.
pub const Bearer = union(enum) {
    /// No sign-in: send without a token, and a 401 makes the server's needs known.
    none,
    /// Send the record's access token, noting `generation` for any refusal.
    token: u64,
    /// The token has expired and a refresh is out or due: read the record again
    /// before sending.
    hold,
    refused: Reason,
};

pub fn bearer(slot: *const Slot, now_seconds: i64) Bearer {
    const expired = slot.expires_at != 0 and now_seconds >= slot.expires_at;
    return switch (slot.phase) {
        .signed_out => .none,
        .needs_sign_in => .{ .refused = slot.reason },
        .claimed => if (expired or slot.own_claim) .hold else .{ .token = slot.generation },
        .ready => if (!expired) .{ .token = slot.generation } else if (slot.has_refresh_token) .hold else .{ .refused = .expired },
    };
}

/// Moves `slot` on by `event` and says what the shell does next.
pub fn step(slot: *Slot, event: Event, now_seconds: i64) Effect {
    return switch (event) {
        .loaded => |loaded| adopt(slot, loaded, now_seconds),
        // A refusal of an older token: the next request carries the newer one.
        .unauthorized => |generation| if (generation != slot.generation) .none else switch (slot.phase) {
            .ready => if (slot.refreshed or !slot.has_refresh_token) needsSignIn(slot, .refused) else claim(slot),
            // Another Host's refresh may still bring a token the server takes; a
            // newer ready record clears this.
            .claimed => if (slot.own_claim) .none else needsSignIn(slot, .refused),
            .signed_out, .needs_sign_in => .none,
        },
        .insufficient_scope => |generation| if (generation != slot.generation) .none else switch (slot.phase) {
            .ready, .claimed => needsSignIn(slot, .more_scope),
            .signed_out, .needs_sign_in => .none,
        },
        .refresh_ended => |ended| ended: {
            if (slot.phase != .claimed or !slot.own_claim) break :ended .none;
            slot.own_claim = false;
            const record = switch (ended) {
                .refused => break :ended needsSignIn(slot, .refused),
                // The claim is now like any other Host's: the next read of the file
                // says whether it still stands.
                .unknown => break :ended .none,
                .refreshed => |record| if (record.state == .ready) record else break :ended needsSignIn(slot, .refused),
                // An unsent claim is tried again at the next request, not in a loop here.
                .unsent => |record| record,
            };
            cache(slot, record);
            break :ended .none;
        },
    };
}

fn adopt(slot: *Slot, loaded: ?Loaded, now_seconds: i64) Effect {
    const record = loaded orelse {
        slot.* = .{};
        return .none;
    };
    // Only a newer, working record clears a refusal: a new sign-in, or another
    // Host's refresh.
    if (slot.phase == .needs_sign_in and (record.generation <= slot.generation or record.state != .ready)) return .none;
    // This Host's own claim answers by `refresh_ended`.
    if (slot.phase == .claimed and slot.own_claim) return .none;
    cache(slot, record);
    return switch (slot.phase) {
        .ready => refreshIfDue(slot, now_seconds),
        // A claim still out when the token expires was left by a Host that stopped:
        // its refresh token may be spent.
        .claimed => if (slot.expires_at != 0 and now_seconds >= slot.expires_at) needsSignIn(slot, .expired) else .none,
        .signed_out, .needs_sign_in => .none,
    };
}

fn cache(slot: *Slot, record: Loaded) void {
    slot.* = .{
        .phase = switch (record.state) {
            .ready => .ready,
            .refresh_pending => .claimed,
            .signed_out => .signed_out,
        },
        .generation = record.generation,
        .expires_at = record.expires_at,
        .has_refresh_token = record.has_refresh_token,
        .refreshed = record.refreshed,
    };
}

fn refreshIfDue(slot: *Slot, now_seconds: i64) Effect {
    if (slot.expires_at == 0 or now_seconds < slot.expires_at -| refresh_margin_seconds) return .none;
    if (slot.has_refresh_token) return claim(slot);
    if (now_seconds >= slot.expires_at) return needsSignIn(slot, .expired);
    return .none;
}

fn claim(slot: *Slot) Effect {
    return enter(slot, .claimed, .none);
}

fn needsSignIn(slot: *Slot, reason: Reason) Effect {
    return enter(slot, .needs_sign_in, reason);
}

/// The one move this Host makes on its own (a record read replaces the whole
/// slot): a claim entered here is always this Host's, and it is the only one
/// that sends a refresh.
fn enter(slot: *Slot, phase: Phase, reason: Reason) Effect {
    slot.phase = phase;
    slot.reason = reason;
    slot.own_claim = phase == .claimed;
    return if (phase == .claimed) .refresh else .none;
}

fn testLoaded(generation: u64, state: auth_record.State, expires_at: i64, has_refresh_token: bool) Loaded {
    return .{ .generation = generation, .state = state, .expires_at = expires_at, .has_refresh_token = has_refresh_token, .refreshed = false };
}

fn refreshedRecord(generation: u64) Loaded {
    var record = testLoaded(generation, .ready, 1_000, true);
    record.refreshed = true;
    return record;
}

test "every phase answers every event by one table" {
    const ready = testLoaded(1, .ready, 1_000, true);
    const Case = struct { from: Slot, event: Event, at: i64 = 0, phase: Phase, effect: Effect = .none, reason: Reason = .none };
    const fresh: Slot = .{ .phase = .ready, .generation = 1, .expires_at = 1_000, .has_refresh_token = true };
    var refreshed = fresh;
    refreshed.refreshed = true;
    var no_refresh = fresh;
    no_refresh.has_refresh_token = false;
    var mine = fresh;
    mine.phase = .claimed;
    mine.own_claim = true;
    var theirs = fresh;
    theirs.phase = .claimed;
    theirs.generation = 2;
    var needs: Slot = fresh;
    needs.phase = .needs_sign_in;
    needs.reason = .refused;
    for ([_]Case{
        // Reading the file.
        .{ .from = .{}, .event = .{ .loaded = null }, .phase = .signed_out },
        .{ .from = fresh, .event = .{ .loaded = null }, .phase = .signed_out },
        .{ .from = .{}, .event = .{ .loaded = ready }, .phase = .ready },
        .{ .from = fresh, .event = .{ .loaded = ready }, .at = 940, .phase = .claimed, .effect = .refresh },
        .{ .from = .{}, .event = .{ .loaded = testLoaded(1, .ready, 1_000, false) }, .at = 940, .phase = .ready },
        .{ .from = .{}, .event = .{ .loaded = testLoaded(1, .ready, 1_000, false) }, .at = 1_000, .phase = .needs_sign_in, .reason = .expired },
        .{ .from = .{}, .event = .{ .loaded = testLoaded(2, .refresh_pending, 1_000, true) }, .phase = .claimed },
        .{ .from = .{}, .event = .{ .loaded = testLoaded(2, .refresh_pending, 1_000, true) }, .at = 1_000, .phase = .needs_sign_in, .reason = .expired },
        .{ .from = .{}, .event = .{ .loaded = testLoaded(2, .signed_out, 0, false) }, .phase = .signed_out },
        .{ .from = needs, .event = .{ .loaded = ready }, .phase = .needs_sign_in, .reason = .refused },
        .{ .from = needs, .event = .{ .loaded = testLoaded(2, .refresh_pending, 1_000, true) }, .phase = .needs_sign_in, .reason = .refused },
        .{ .from = needs, .event = .{ .loaded = testLoaded(2, .ready, 1_000, true) }, .phase = .ready },
        .{ .from = mine, .event = .{ .loaded = testLoaded(2, .refresh_pending, 1_000, true) }, .phase = .claimed },
        .{ .from = theirs, .event = .{ .loaded = refreshedRecord(3) }, .phase = .ready },
        // A 401.
        .{ .from = fresh, .event = .{ .unauthorized = 1 }, .phase = .claimed, .effect = .refresh },
        .{ .from = fresh, .event = .{ .unauthorized = 0 }, .phase = .ready },
        .{ .from = refreshed, .event = .{ .unauthorized = 1 }, .phase = .needs_sign_in, .reason = .refused },
        .{ .from = no_refresh, .event = .{ .unauthorized = 1 }, .phase = .needs_sign_in, .reason = .refused },
        .{ .from = mine, .event = .{ .unauthorized = 1 }, .phase = .claimed },
        .{ .from = theirs, .event = .{ .unauthorized = 2 }, .phase = .needs_sign_in, .reason = .refused },
        .{ .from = .{}, .event = .{ .unauthorized = 0 }, .phase = .signed_out },
        .{ .from = needs, .event = .{ .unauthorized = 1 }, .phase = .needs_sign_in, .reason = .refused },
        // A 403 asking for more scope.
        .{ .from = fresh, .event = .{ .insufficient_scope = 1 }, .phase = .needs_sign_in, .reason = .more_scope },
        .{ .from = fresh, .event = .{ .insufficient_scope = 0 }, .phase = .ready },
        .{ .from = theirs, .event = .{ .insufficient_scope = 2 }, .phase = .needs_sign_in, .reason = .more_scope },
        // This Host's refresh ends.
        .{ .from = mine, .event = .{ .refresh_ended = .{ .refreshed = refreshedRecord(3) } }, .phase = .ready },
        .{ .from = mine, .event = .{ .refresh_ended = .{ .refreshed = testLoaded(3, .signed_out, 0, false) } }, .phase = .needs_sign_in, .reason = .refused },
        .{ .from = mine, .event = .{ .refresh_ended = .refused }, .phase = .needs_sign_in, .reason = .refused },
        .{ .from = mine, .event = .{ .refresh_ended = .{ .unsent = testLoaded(3, .ready, 1_000, true) } }, .phase = .ready },
        .{ .from = mine, .event = .{ .refresh_ended = .{ .unsent = testLoaded(2, .refresh_pending, 1_000, true) } }, .phase = .claimed },
        .{ .from = mine, .event = .{ .refresh_ended = .unknown }, .phase = .claimed },
        .{ .from = fresh, .event = .{ .refresh_ended = .refused }, .phase = .ready },
        .{ .from = theirs, .event = .{ .refresh_ended = .refused }, .phase = .claimed },
        .{ .from = .{}, .event = .{ .refresh_ended = .{ .refreshed = ready } }, .phase = .signed_out },
    }, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var slot = case.from;
        try std.testing.expectEqual(case.effect, step(&slot, case.event, case.at));
        try std.testing.expectEqual(case.phase, slot.phase);
        if (case.phase == .needs_sign_in) try std.testing.expectEqual(case.reason, slot.reason);
    }
}

test "a refreshed token refused again asks for sign-in, on every Host and after a restart" {
    var slot: Slot = .{};
    _ = step(&slot, .{ .loaded = testLoaded(1, .ready, 0, true) }, 0);
    try std.testing.expectEqual(Bearer{ .token = 1 }, bearer(&slot, 0));
    try std.testing.expectEqual(Effect.refresh, step(&slot, .{ .unauthorized = 1 }, 0));
    try std.testing.expectEqual(Bearer.hold, bearer(&slot, 0));
    try std.testing.expectEqual(Effect.none, step(&slot, .{ .refresh_ended = .{ .refreshed = refreshedRecord(3) } }, 0));
    try std.testing.expectEqual(Bearer{ .token = 3 }, bearer(&slot, 0));
    try std.testing.expectEqual(Effect.none, step(&slot, .{ .unauthorized = 3 }, 0));
    try std.testing.expectEqual(Bearer{ .refused = .refused }, bearer(&slot, 0));
    // Another Host, or this one restarted, reads the refreshed record fresh.
    var other: Slot = .{};
    _ = step(&other, .{ .loaded = refreshedRecord(3) }, 0);
    try std.testing.expectEqual(Effect.none, step(&other, .{ .unauthorized = 3 }, 0));
    try std.testing.expectEqual(Phase.needs_sign_in, other.phase);
    // Only a new sign-in, a newer record, brings it back.
    _ = step(&slot, .{ .loaded = testLoaded(4, .ready, 0, true) }, 0);
    try std.testing.expectEqual(Bearer{ .token = 4 }, bearer(&slot, 0));
}

test "a refresh that never reached the server leaves the token refreshable" {
    var slot: Slot = .{};
    try std.testing.expectEqual(Effect.none, step(&slot, .{ .loaded = testLoaded(1, .ready, 1_000, true) }, 0));
    try std.testing.expectEqual(Effect.refresh, step(&slot, .{ .unauthorized = 1 }, 0));
    try std.testing.expectEqual(Effect.none, step(&slot, .{ .refresh_ended = .{ .unsent = testLoaded(3, .ready, 1_000, true) } }, 0));
    try std.testing.expectEqual(Effect.refresh, step(&slot, .{ .unauthorized = 3 }, 0));
    // One claimed because the token was due is claimed again at the next read.
    try std.testing.expectEqual(Effect.none, step(&slot, .{ .refresh_ended = .{ .unsent = testLoaded(5, .ready, 1_000, true) } }, 950));
    try std.testing.expectEqual(Effect.refresh, step(&slot, .{ .loaded = testLoaded(5, .ready, 1_000, true) }, 950));
}

test "a token near its expiry is still sent; an expired one waits for a refresh or is refused" {
    var slot: Slot = .{ .phase = .ready, .generation = 1, .expires_at = 1_000, .has_refresh_token = true };
    try std.testing.expectEqual(Bearer{ .token = 1 }, bearer(&slot, 999));
    try std.testing.expectEqual(Bearer.hold, bearer(&slot, 1_000));
    slot.has_refresh_token = false;
    try std.testing.expectEqual(Bearer{ .refused = .expired }, bearer(&slot, 1_000));
    slot.expires_at = 0;
    try std.testing.expectEqual(Bearer{ .token = 1 }, bearer(&slot, std.math.maxInt(i64)));
    var theirs: Slot = .{ .phase = .claimed, .generation = 2, .expires_at = 1_000 };
    try std.testing.expectEqual(Bearer{ .token = 2 }, bearer(&theirs, 999));
    try std.testing.expectEqual(Bearer.hold, bearer(&theirs, 1_000));
    theirs.own_claim = true;
    try std.testing.expectEqual(Bearer.hold, bearer(&theirs, 0));
    try std.testing.expectEqual(Bearer.none, bearer(&Slot{}, 0));
}
