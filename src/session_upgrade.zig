const std = @import("std");
const upgrade_status = @import("upgrade_status.zig");
const state_marks = @import("marks.zig");

pub const Outcome = upgrade_status.Outcome;

pub const After = enum {
    open,
    reobserving,
    blocked,

    pub const Event = union(enum) {
        run_ended: Outcome,
        blocked,
        reobserved,
    };

    /// A blocked Upgrade stays blocked through an unchanged run: only another
    /// Upgrade or a changed Rui lifts a block, and a listing does not.
    pub fn next(self: After, event: Event) After {
        return switch (event) {
            .run_ended => |outcome| switch (outcome) {
                .unchanged => if (self == .blocked) .blocked else .reobserving,
                .compatible => .reobserving,
                .incompatible => .blocked,
            },
            .blocked => .blocked,
            .reobserved => if (self == .reobserving) .open else self,
        };
    }
};

pub const Phase = enum {
    quiescing,
    blocked,
    reobserving,
    active,
};

pub const recovery_words = "This window can't continue after the update. Open rui in a new terminal.";
pub const rereading = "Reading this chat…";

pub fn refusal(phase: Phase) state_marks.Say {
    return switch (phase) {
        .quiescing => .attention("Updating; nothing sent."),
        .reobserving => .attention("Reading this chat after the update; nothing sent."),
        .blocked => .attention(recovery_words),
        .active => unreachable,
    };
}

pub fn relaunch(outcome: Outcome, has_guidance: bool) bool {
    return switch (outcome) {
        .unchanged => false,
        .incompatible => true,
        .compatible => !has_guidance,
    };
}

pub const Upgrade = struct {
    available: ?upgrade_status.Version = null,
    run: ?upgrade_status.Run = null,
    after: After = .open,

    pub fn going(self: Upgrade) bool {
        return if (self.run) |run| run.going() else false;
    }

    pub fn held(self: Upgrade) bool {
        return self.going() or self.after != .open;
    }

    pub fn takesEscape(self: Upgrade) bool {
        return if (self.run) |run| run.takesEscape() else false;
    }

    pub fn start(self: *Upgrade) bool {
        if (self.going()) return false;
        self.run = .checking;
        return true;
    }

    pub fn stand(self: *Upgrade, run: upgrade_status.Run) void {
        std.debug.assert(self.going());
        self.run = run;
        if (run == .ended) self.after = self.after.next(.{ .run_ended = run.ended.outcome });
    }

    pub fn block(self: *Upgrade) void {
        self.after = self.after.next(.blocked);
    }

    pub fn reobserved(self: *Upgrade) void {
        self.after = self.after.next(.reobserved);
    }

    pub fn phase(self: Upgrade, stale: bool) Phase {
        if (self.going()) return .quiescing;
        return switch (self.after) {
            .blocked => .blocked,
            .reobserving => .reobserving,
            .open => if (stale) .reobserving else .active,
        };
    }
};

const ended_unchanged: upgrade_status.Run = .{ .ended = .{ .how = .cancelled, .outcome = .unchanged } };
const ended_compatible: upgrade_status.Run = .{ .ended = .{ .how = .{ .upgraded = .{ .version = .{ .schema = 61, .patch = 0 }, .restarted = true } }, .outcome = .compatible } };
const ended_incompatible: upgrade_status.Run = .{ .ended = .{ .how = .{ .incompatible = .{ .schema = 61, .patch = 0 } }, .outcome = .incompatible } };

test "an Upgrade holds Host requests from its start until the listing is read under the selected Rui" {
    var upgrade: Upgrade = .{};
    try std.testing.expect(!upgrade.held() and !upgrade.takesEscape() and upgrade.phase(false) == .active);
    try std.testing.expect(upgrade.start());
    try std.testing.expect(upgrade.held() and upgrade.takesEscape() and upgrade.phase(false) == .quiescing);
    upgrade.stand(.{ .installing = .{ .found = .{ .host = .none }, .step = .publishing } });
    try std.testing.expect(!upgrade.start() and upgrade.run.? == .installing and !upgrade.takesEscape());
    upgrade.stand(ended_compatible);
    try std.testing.expect(upgrade.held() and !upgrade.going() and upgrade.phase(false) == .reobserving);
    upgrade.reobserved();
    try std.testing.expect(!upgrade.held());
    try std.testing.expectEqual(Phase.reobserving, upgrade.phase(true));
    try std.testing.expectEqual(Phase.active, upgrade.phase(false));
}

test "a block lasts until another Upgrade, and a listing does not lift it" {
    var upgrade: Upgrade = .{};
    _ = upgrade.start();
    upgrade.stand(ended_incompatible);
    try std.testing.expect(upgrade.held() and upgrade.phase(false) == .blocked and upgrade.phase(true) == .blocked);
    upgrade.reobserved();
    try std.testing.expectEqual(After.blocked, upgrade.after);
    try std.testing.expect(upgrade.start());
    try std.testing.expectEqual(Phase.quiescing, upgrade.phase(false));
    upgrade.stand(ended_unchanged);
    try std.testing.expectEqual(After.blocked, upgrade.after);
    _ = upgrade.start();
    upgrade.stand(ended_compatible);
    try std.testing.expectEqual(After.reobserving, upgrade.after);
}

test "an unchanged run reads the listing again, and a conversation's failure blocks" {
    var upgrade: Upgrade = .{};
    _ = upgrade.start();
    upgrade.stand(ended_unchanged);
    try std.testing.expectEqual(After.reobserving, upgrade.after);
    upgrade.reobserved();
    try std.testing.expectEqual(After.open, upgrade.after);
    _ = upgrade.start();
    upgrade.block();
    try std.testing.expectEqual(Phase.quiescing, upgrade.phase(true));
    upgrade.stand(ended_unchanged);
    try std.testing.expectEqual(Phase.blocked, upgrade.phase(true));
}

test "an incompatible outcome always relaunches and a compatible one only without guidance" {
    for (std.enums.values(Outcome)) |outcome| {
        for ([_]bool{ false, true }) |guidance| {
            try std.testing.expectEqual(outcome == .incompatible or (outcome == .compatible and !guidance), relaunch(outcome, guidance));
        }
    }
}

test "an After takes only the allowed run, block and reobserve transitions" {
    const events = [_]After.Event{
        .{ .run_ended = .unchanged },
        .{ .run_ended = .compatible },
        .{ .run_ended = .incompatible },
        .blocked,
        .reobserved,
    };
    const expected = [_][5]After{
        .{ .reobserving, .reobserving, .blocked, .blocked, .open },
        .{ .reobserving, .reobserving, .blocked, .blocked, .open },
        .{ .blocked, .reobserving, .blocked, .blocked, .blocked },
    };
    const froms = [_]After{ .open, .reobserving, .blocked };
    for (froms, expected) |from, row| {
        for (events, row) |event, to| {
            try std.testing.expectEqual(to, from.next(event));
        }
    }
}
