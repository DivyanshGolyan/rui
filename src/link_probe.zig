const std = @import("std");

pub const State = struct {
    writes: u64 = 0,
    clean_at: ?u64 = null,
    stops_clean_at: ?u64 = null,

    pub fn wrote(state: *State) void {
        state.writes +%= 1;
    }

    pub fn forget(state: *State) void {
        state.clean_at = null;
        state.stops_clean_at = null;
    }

    pub fn quiet(state: *const State) bool {
        return state.clean_at == state.writes;
    }

    pub fn found(state: *State, seen: u64, any: bool) void {
        state.clean_at = if (any) null else seen;
    }

    pub fn stopsQuiet(state: *const State) bool {
        return state.stops_clean_at == state.writes;
    }

    pub fn foundStops(state: *State, seen: u64, any: bool) void {
        state.stops_clean_at = if (any) null else seen;
    }
};

test "the link probes rest only while no link was written since they last found nothing" {
    var state: State = .{};
    try std.testing.expect(!state.quiet());
    const first = state.writes;
    state.found(first, false);
    try std.testing.expect(state.quiet());
    state.wrote();
    try std.testing.expect(!state.quiet());
    const second = state.writes;
    state.wrote();
    state.found(second, false);
    try std.testing.expect(!state.quiet());
    state.found(state.writes, true);
    try std.testing.expect(!state.quiet());
    state.found(state.writes, false);
    try std.testing.expect(state.quiet());
    state.forget();
    try std.testing.expect(!state.quiet());
}

test "the stop probe rests on its own mark, so finding no other signal never hides a stop written since" {
    var state: State = .{};
    try std.testing.expect(!state.stopsQuiet());
    state.foundStops(state.writes, false);
    try std.testing.expect(state.stopsQuiet());
    const seen = state.writes;
    state.wrote();
    state.found(state.writes, false);
    try std.testing.expect(state.quiet() and !state.stopsQuiet());
    state.foundStops(seen, false);
    try std.testing.expect(!state.stopsQuiet());
    state.foundStops(state.writes, true);
    try std.testing.expect(!state.stopsQuiet());
    state.foundStops(state.writes, false);
    state.forget();
    try std.testing.expect(!state.stopsQuiet());
}
