const std = @import("std");

pub const State = struct {
    writes: std.atomic.Value(u64) = .init(0),
    clean_at: std.atomic.Value(u64) = .init(none),
    stops_clean_at: std.atomic.Value(u64) = .init(none),

    const none = std.math.maxInt(u64);

    pub fn wrote(state: *State) void {
        _ = state.writes.fetchAdd(1, .release);
    }

    pub fn mark(state: *const State) u64 {
        return state.writes.load(.acquire);
    }

    pub fn forget(state: *State) void {
        state.clean_at.store(none, .release);
        state.stops_clean_at.store(none, .release);
    }

    pub fn quiet(state: *const State) bool {
        return state.clean_at.load(.acquire) == state.mark();
    }

    pub fn found(state: *State, seen: u64, any: bool) void {
        state.clean_at.store(if (any) none else seen, .release);
    }

    pub fn stopsQuiet(state: *const State) bool {
        return state.stops_clean_at.load(.acquire) == state.mark();
    }

    pub fn foundStops(state: *State, seen: u64, any: bool) void {
        state.stops_clean_at.store(if (any) none else seen, .release);
    }
};

test "the link probes rest only while no link was written since they last found nothing" {
    var state: State = .{};
    try std.testing.expect(!state.quiet());
    const first = state.mark();
    state.found(first, false);
    try std.testing.expect(state.quiet());
    state.wrote();
    try std.testing.expect(!state.quiet());
    const second = state.mark();
    state.wrote();
    state.found(second, false);
    try std.testing.expect(!state.quiet());
    state.found(state.mark(), true);
    try std.testing.expect(!state.quiet());
    state.found(state.mark(), false);
    try std.testing.expect(state.quiet());
    state.forget();
    try std.testing.expect(!state.quiet());
}

test "the stop probe rests on its own mark, so finding no other signal never hides a stop written since" {
    var state: State = .{};
    try std.testing.expect(!state.stopsQuiet());
    state.foundStops(state.mark(), false);
    try std.testing.expect(state.stopsQuiet());
    const seen = state.mark();
    state.wrote();
    state.found(state.mark(), false);
    try std.testing.expect(state.quiet() and !state.stopsQuiet());
    state.foundStops(seen, false);
    try std.testing.expect(!state.stopsQuiet());
    state.foundStops(state.mark(), true);
    try std.testing.expect(!state.stopsQuiet());
    state.foundStops(state.mark(), false);
    state.forget();
    try std.testing.expect(!state.stopsQuiet());
}
