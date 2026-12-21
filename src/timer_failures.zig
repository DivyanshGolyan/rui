const std = @import("std");
const activity = @import("activity_facts.zig");
const diagnostic = @import("diagnostic.zig");
const presentation = @import("failure_presentation.zig");
const Item = activity.Item;

pub const boundaries = @import("activity_read.zig").ActivityPage.Kinds.initMany(&.{ .turn_ended, .stop, .session_changed });

pub const Page = struct {
    previous: ?Failure = null,

    pub fn observe(self: *Page, item: *const Item) ?u64 {
        switch (item.value) {
            .turn_ended => |*ended| {
                const previous = self.previous;
                self.previous = Failure.from(item.position, ended);
                const current = self.previous orelse return null;
                const prior = previous orelse return null;
                return if (current.follows(prior)) prior.position else null;
            },
            else => if (boundaries.contains(item.value)) {
                self.previous = null;
            },
        }
        return null;
    }
};

const Failure = struct {
    position: u64,
    turn: u64,
    source: activity.TimerSource,
    session: [@import("session_id.zig").bytes]u8,
    ending: @import("turn_ending.zig").TurnEnding,
    evidence: diagnostic.Evidence,
    chatgpt: bool,

    fn from(position: u64, ended: *const Item.TurnEnded) ?Failure {
        if (!ended.timer_update or ended.ending.sign() != .failed) return null;
        const source = ended.timer_source orelse return null;
        const row = ended.diagnostic orelse return null;
        if (!row.settled or row.retry_due_ms != null or row.subject != .model or row.subject.model.operation != ended.operation) return null;
        const evidence = row.evidence orelse return null;
        if (evidence.dropped != 0 or !known(evidence.primary)) return null;
        if (evidence.renewal) |renewal| {
            if (presentation.renewalOutcome(renewal) == null and !known(renewal)) return null;
        } else if (row.claimed) return null;
        if (evidence.cleanup) |cause| if (!knownCause(cause)) return null;
        return .{ .position = position, .turn = ended.turn, .source = source, .session = ended.session.bytes, .ending = ended.ending, .evidence = evidence, .chatgpt = ended.chatgpt };
    }

    fn follows(self: Failure, prior: Failure) bool {
        return self.position > prior.position and self.turn > prior.turn and
            self.source.ordinal > prior.source.ordinal and self.source.ordinal - prior.source.ordinal == 1 and
            self.source.action_id == prior.source.action_id and self.source.settings_revision == prior.source.settings_revision and
            self.ending == prior.ending and self.chatgpt == prior.chatgpt and std.mem.eql(u8, &self.session, &prior.session) and
            std.meta.eql(self.evidence, prior.evidence);
    }
};

fn known(fact: diagnostic.Fact) bool {
    return fact.effect != .unknown and knownCause(fact.cause);
}

fn knownCause(cause: diagnostic.Cause) bool {
    return switch (cause) {
        .unknown => false,
        .interrupted, .http => true,
        inline else => |detail| detail != .unknown,
    };
}

fn failure(n: u64) Item {
    return .{ .position = n * 7, .at = 1, .value = .{ .turn_ended = .{
        .session = .{ .bytes = "k7m2qx".*, .len = 6 },
        .turn = n * 3,
        .operation = n,
        .ending = .failed,
        .code = .{},
        .content = null,
        .timer_update = true,
        .timer_source = .{ .action_id = 8, .ordinal = n, .settings_revision = 2 },
        .diagnostic = .{ .subject = .{ .model = .{ .operation = n, .attempt = 1 } }, .observed_at = n, .evidence = .{ .primary = .{ .cause = .{ .http = 401 }, .effect = .answered } } },
    } } };
}

test "timer failures link only proven consecutive publications with identical known outcomes" {
    var page: Page = .{};
    try std.testing.expectEqual(null, page.observe(&failure(1)));
    var next = failure(2);
    next.value.turn_ended.diagnostic.?.subject.model.attempt = 2;
    try std.testing.expectEqual(7, page.observe(&next));
    try std.testing.expectEqual(null, page.observe(&next));
    try std.testing.expectEqual(null, page.observe(&failure(4)));
    for (0..15) |index| {
        var changed = failure(2);
        const ended = &changed.value.turn_ended;
        const row = &ended.diagnostic.?;
        switch (index) {
            0 => ended.timer_source = null,
            1 => ended.timer_source.?.action_id += 1,
            2 => ended.timer_source.?.settings_revision += 1,
            3 => ended.session.bytes[0] = 'b',
            4 => ended.turn = 3,
            5 => changed.position = 7,
            6 => ended.ending = .done,
            7 => row.evidence.?.primary.effect = .possible,
            8 => row.evidence.?.primary.cause = .{ .http = 403 },
            9 => row.evidence.?.renewal = .{ .cause = .{ .credential = .login_required }, .effect = .excluded },
            10 => row.claimed = true,
            11 => row.evidence = null,
            12 => row.settled = false,
            13 => row.retry_due_ms = 9,
            14 => ended.diagnostic = null,
            else => unreachable,
        }
        page = .{};
        _ = page.observe(&failure(1));
        try std.testing.expectEqual(null, page.observe(&changed));
    }
}

test "timer failures split at invisible success, page seams and identical unknown reasons" {
    var page: Page = .{};
    _ = page.observe(&failure(1));
    var success = failure(1);
    success.value.turn_ended.ending = .done;
    _ = page.observe(&success);
    try std.testing.expectEqual(null, page.observe(&failure(2)));
    page = .{};
    try std.testing.expectEqual(null, page.observe(&failure(3)));
    for (4..6) |n| {
        var item = failure(n);
        item.value.turn_ended.diagnostic.?.evidence.?.primary.cause = .{ .credential = .unknown };
        try std.testing.expectEqual(null, page.observe(&item));
    }
}

test "timer failures track renewal certainty and restart after a recovery" {
    var page: Page = .{};
    for (1..8) |n| {
        var item = failure(n);
        const ended = &item.value.turn_ended;
        const row = &ended.diagnostic.?;
        row.claimed = true;
        row.evidence.?.renewal = .{ .cause = .{ .credential = .renewal }, .effect = if (n < 3) .possible else .answered };
        if (n == 5) ended.ending = .done;
        const previous: ?u64 = switch (n) {
            2, 4, 7 => (n - 1) * 7,
            else => null,
        };
        try std.testing.expectEqual(previous, page.observe(&item));
    }
}

test "timer failures distinguish definite renewals from unknown outcomes" {
    const Case = struct { first: ?diagnostic.Effect, second: ?diagnostic.Effect, linked: bool };
    for ([_]Case{
        .{ .first = .committed, .second = .committed, .linked = true },
        .{ .first = .excluded, .second = .excluded, .linked = true },
        .{ .first = .committed, .second = .excluded, .linked = false },
        .{ .first = .unknown, .second = .unknown, .linked = false },
        .{ .first = .possible, .second = .possible, .linked = false },
        .{ .first = .answered, .second = .answered, .linked = false },
        .{ .first = null, .second = null, .linked = false },
    }) |case| {
        var page: Page = .{};
        for ([_]?diagnostic.Effect{ case.first, case.second }, 1..) |effect, n| {
            var item = failure(n);
            const row = &item.value.turn_ended.diagnostic.?;
            row.claimed = true;
            if (effect) |value| row.evidence.?.renewal = .{ .effect = value };
            const expected: ?u64 = if (n == 2 and case.linked) failure(1).position else null;
            try std.testing.expectEqual(expected, page.observe(&item));
        }
    }
}

test "timer failures keep unknown primary and cleanup causes separate after renewal" {
    for ([_]bool{ true, false }) |primary| {
        var page: Page = .{};
        for (1..3) |n| {
            var item = failure(n);
            const evidence = &item.value.turn_ended.diagnostic.?.evidence.?;
            evidence.renewal = .{ .effect = .committed };
            if (primary) evidence.primary = .{ .effect = .excluded } else evidence.cleanup = .unknown;
            try std.testing.expectEqual(null, page.observe(&item));
        }
    }
}
