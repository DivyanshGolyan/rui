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

    /// What the settings line shows: the release on offer and the run's standing.
    pub fn target(self: Upgrade) upgrade_status.Target {
        return .{ .available = self.available, .run = self.run };
    }

    /// Whether `available` differs from the release already on offer.
    pub fn offerChanges(self: Upgrade, available: ?upgrade_status.Version) bool {
        return !std.meta.eql(available, self.available);
    }

    /// Whether a running upgrade's job now stands somewhere other than the overview last heard.
    pub fn runChanges(self: Upgrade, run: upgrade_status.Run) bool {
        return !std.meta.eql(@as(?upgrade_status.Run, run), self.run);
    }

    /// How the last run ended; unchanged while none has ended.
    pub fn outcome(self: Upgrade) Outcome {
        const run = self.run orelse return .unchanged;
        return if (run == .ended) run.ended.outcome else .unchanged;
    }

    /// Whether the overview must not service chats: the upgrade blocked them.
    pub fn blocked(self: Upgrade) bool {
        return self.after == .blocked;
    }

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

/// What the open chat owes once an Upgrade ends: an Activity read under the new Rui, when it has one.
pub const Chat = struct {
    owes_read: bool = false,

    pub const Event = union(enum) {
        /// The chat let go of its work for an update. Only a chat with a Session owes a fresh read, and
        /// only from here: an older read cannot attest to the Activity after the update.
        quiesced: struct { addressed: bool },
        /// An Activity read landed.
        read_landed,
    };

    pub fn update(self: *Chat, event: Event) void {
        self.owes_read = switch (event) {
            .quiesced => |quiesced| quiesced.addressed,
            .read_landed => false,
        };
    }

    pub fn phase(self: Chat, upgrade: Upgrade) Phase {
        return upgrade.phase(self.owes_read);
    }

    pub const Reader = enum { idle, running, done };
    pub const Reread = enum { none, settle, read };

    /// While the chat reads itself again after an update: settle a finished read, start the owed one, or neither.
    pub fn reread(self: Chat, upgrade: Upgrade, reader: Reader) Reread {
        if (self.phase(upgrade) != .reobserving) return .none;
        return switch (reader) {
            .done => .settle,
            .running => .none,
            .idle => if (self.owes_read) .read else .none,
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

test "after an update an addressed chat reads itself once, settling a finished read first, and only while it rereads" {
    const Reader = Chat.Reader;
    for ([_]bool{ false, true }) |addressed| for ([_]After{ .open, .reobserving, .blocked }) |after| for ([_]bool{ false, true }) |going| for (std.enums.values(Reader)) |reader| {
        errdefer std.debug.print("addressed={} after={s} going={} reader={s}\n", .{ addressed, @tagName(after), going, @tagName(reader) });
        var chat: Chat = .{};
        chat.update(.{ .quiesced = .{ .addressed = addressed } });
        const upgrade: Upgrade = .{ .after = after, .run = if (going) .checking else null };
        const phase = chat.phase(upgrade);
        try std.testing.expectEqual(upgrade.phase(addressed), phase);
        const want: Chat.Reread = if (phase != .reobserving) .none else switch (reader) {
            .done => .settle,
            .running => .none,
            .idle => if (addressed) .read else .none,
        };
        try std.testing.expectEqual(want, chat.reread(upgrade, reader));
        chat.update(.read_landed);
        try std.testing.expectEqual(upgrade.phase(false), chat.phase(upgrade));
        if (reader == .idle) try std.testing.expectEqual(Chat.Reread.none, chat.reread(upgrade, reader));
    };
}

test "the overview hears an Upgrade's offer, standing, outcome and block from it" {
    var upgrade: Upgrade = .{};
    try std.testing.expectEqual(Outcome.unchanged, upgrade.outcome());
    try std.testing.expect(upgrade.offerChanges(.{ .schema = 77, .patch = 0 }) and !upgrade.offerChanges(null));
    upgrade.available = .{ .schema = 77, .patch = 0 };
    try std.testing.expect(!upgrade.offerChanges(.{ .schema = 77, .patch = 0 }) and upgrade.offerChanges(null));
    _ = upgrade.start();
    try std.testing.expect(!upgrade.runChanges(.checking) and upgrade.runChanges(ended_incompatible));
    try std.testing.expectEqual(Outcome.unchanged, upgrade.outcome());
    try std.testing.expect(std.meta.eql(upgrade.target(), .{ .available = upgrade.available, .run = .checking }));
    upgrade.stand(ended_incompatible);
    try std.testing.expectEqual(ended_incompatible.ended.outcome, upgrade.outcome());
    try std.testing.expect(upgrade.blocked());
}
