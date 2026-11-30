const std = @import("std");

/// Lifecycle of a job's work, decided by `next`. A finished job is never
/// reopened, and a release after the work has settled changes nothing.
pub const State = enum(u8) {
    running,
    done,
    abandoned,

    pub const Event = enum { work_finished, released };

    pub fn next(self: State, event: Event) State {
        if (self != .running) return self;
        return switch (event) {
            .work_finished => .done,
            .released => .abandoned,
        };
    }
};

test "a job's state takes only the allowed transitions" {
    const cases = [_]struct { from: State, event: State.Event, to: State }{
        .{ .from = .running, .event = .work_finished, .to = .done },
        .{ .from = .running, .event = .released, .to = .abandoned },
        .{ .from = .done, .event = .work_finished, .to = .done },
        .{ .from = .done, .event = .released, .to = .done },
        .{ .from = .abandoned, .event = .work_finished, .to = .abandoned },
        .{ .from = .abandoned, .event = .released, .to = .abandoned },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.to, case.from.next(case.event));
    }
}
