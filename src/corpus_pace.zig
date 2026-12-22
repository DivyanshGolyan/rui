const std = @import("std");

pub const gap_ns: u64 = 200_000_000;

pub const Step = union(enum) {
    current,
    index,
    wait_ns: u64,

    pub fn waitMs(self: Step, deadline_ms: u64) ?u64 {
        return switch (self) {
            .current => deadline_ms,
            .index => null,
            .wait_ns => |ns| @min(deadline_ms, std.math.divCeil(u64, ns, 1_000_000) catch unreachable),
        };
    }
};

pub const Pace = struct {
    through: ?u64 = null,
    taken: u64 = 0,
    started_ns: ?u64 = null,
    behind: bool = false,

    pub fn step(self: *Pace, now_ns: u64, generation: u64) Step {
        if (!self.behind) {
            if (self.through == generation) return .current;
            if (self.started_ns) |started| {
                const since = now_ns - started;
                if (since < gap_ns) return .{ .wait_ns = gap_ns - since };
            }
            self.started_ns = now_ns;
        }
        self.taken = generation;
        return .index;
    }

    pub fn finished(self: *Pace, pending: bool) Step {
        self.behind = pending;
        if (pending) return .index;
        self.through = self.taken;
        return .current;
    }

    pub fn failed(self: *Pace) Step {
        return self.finished(false);
    }
};

const Turn = struct {
    at: u64,
    generation: u64,
    want: Step,
    result: ?enum { caught_up, behind, failed } = null,
};

fn expectTurns(turns: []const Turn) !void {
    var pace: Pace = .{};
    for (turns) |turn| {
        try std.testing.expectEqual(turn.want, pace.step(turn.at, turn.generation));
        const result = turn.result orelse continue;
        const left = switch (result) {
            .caught_up => pace.finished(false),
            .behind => pace.finished(true),
            .failed => pace.failed(),
        };
        try std.testing.expectEqual(@as(Step, if (result == .behind) .index else .current), left);
    }
}

test "corpus pace starts a catch-up at most once per gap and lets a behind one run on" {
    const t: u64 = 7 * gap_ns;
    const first: Turn = .{ .at = t, .generation = 1, .want = .index, .result = .caught_up };
    const cases = [_][]const Turn{
        &.{first},
        &.{ .{ .at = 0, .generation = 0, .want = .index, .result = .caught_up }, .{ .at = 1, .generation = 0, .want = .current } },
        &.{ first, .{ .at = t + 1, .generation = 2, .want = .{ .wait_ns = gap_ns - 1 } }, .{ .at = t + gap_ns - 1, .generation = 3, .want = .{ .wait_ns = 1 } } },
        &.{ first, .{ .at = t + 1, .generation = 2, .want = .{ .wait_ns = gap_ns - 1 } }, .{ .at = t + gap_ns, .generation = 2, .want = .index, .result = .caught_up } },
        &.{ first, .{ .at = t + 3 * gap_ns, .generation = 2, .want = .index, .result = .caught_up } },
        &.{ first, .{ .at = t + 1, .generation = 1, .want = .current }, .{ .at = t + 3 * gap_ns, .generation = 1, .want = .current } },
        &.{
            .{ .at = t, .generation = 1, .want = .index, .result = .behind },
            .{ .at = t + 1, .generation = 1, .want = .index, .result = .behind },
            .{ .at = t + 2, .generation = 2, .want = .index, .result = .caught_up },
            .{ .at = t + 3, .generation = 2, .want = .current },
            .{ .at = t + 4, .generation = 3, .want = .{ .wait_ns = gap_ns - 4 } },
        },
        &.{
            .{ .at = t, .generation = 1, .want = .index, .result = .behind },
            .{ .at = t + gap_ns, .generation = 1, .want = .index, .result = .caught_up },
            .{ .at = t + gap_ns + 1, .generation = 2, .want = .index },
        },
        &.{ first, .{ .at = t + 1, .generation = 2, .want = .{ .wait_ns = gap_ns - 1 } }, .{ .at = t + gap_ns, .generation = 2, .want = .index, .result = .caught_up }, .{ .at = t + gap_ns + 1, .generation = 3, .want = .{ .wait_ns = gap_ns - 1 } } },
        &.{
            .{ .at = t, .generation = 1, .want = .index, .result = .failed },
            .{ .at = t + 1, .generation = 1, .want = .current },
            .{ .at = t + 2, .generation = 2, .want = .{ .wait_ns = gap_ns - 2 } },
        },
        &.{
            .{ .at = t, .generation = 1, .want = .index, .result = .behind },
            .{ .at = t + 1, .generation = 1, .want = .index, .result = .failed },
            .{ .at = t + 2, .generation = 1, .want = .current },
        },
    };
    for (cases) |turns| try expectTurns(turns);
}

test "the loop waits no longer than the pending indexing gap, in whole milliseconds rounded up" {
    const cases = [_]struct { step: Step, deadline_ms: u64, want: ?u64 }{
        .{ .step = .index, .deadline_ms = 100, .want = null },
        .{ .step = .index, .deadline_ms = 0, .want = null },
        .{ .step = .{ .wait_ns = 40_000_000 }, .deadline_ms = 100, .want = 40 },
        .{ .step = .{ .wait_ns = 150_000_000 }, .deadline_ms = 100, .want = 100 },
        .{ .step = .{ .wait_ns = 1 }, .deadline_ms = 100, .want = 1 },
        .{ .step = .{ .wait_ns = 1_000_001 }, .deadline_ms = 100, .want = 2 },
        .{ .step = .{ .wait_ns = gap_ns }, .deadline_ms = std.math.maxInt(u64), .want = 200 },
        .{ .step = .{ .wait_ns = 1 }, .deadline_ms = 0, .want = 0 },
        .{ .step = .current, .deadline_ms = 100, .want = 100 },
        .{ .step = .current, .deadline_ms = 0, .want = 0 },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, case.step.waitMs(case.deadline_ms));
}
