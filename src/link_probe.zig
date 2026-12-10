const std = @import("std");

pub const State = struct {
    writes: u64 = 0,
    clean_at: ?u64 = null,

    pub fn wrote(state: *State) void {
        state.writes +%= 1;
    }

    pub fn forget(state: *State) void {
        state.clean_at = null;
    }

    pub fn quiet(state: *const State) bool {
        return state.clean_at == state.writes;
    }

    pub fn found(state: *State, seen: u64, any: bool) void {
        state.clean_at = if (any) null else seen;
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
