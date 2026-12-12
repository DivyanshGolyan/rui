const std = @import("std");
const readiness_rule = @import("readiness_rule.zig");

pub const Kind = enum { message, open_turn_message, tool_continuation };

pub const Facts = struct {
    importing: bool,
    turn: ?Turn,
    waiting_skills: u64 = 0,
    waiting_weight: Weight = .{},
};

pub const Turn = struct {
    id: u64,
    first_admission: u64,
    input_cutoff: u64,
    state: readiness_rule.Turn,
};

pub const Queued = struct {
    admission: u64,
    retry: bool,
};

pub const Weight = struct {
    bytes: u64 = 0,
    parts: u64 = 0,
    skill_bytes: u64 = 0,

    pub fn minus(self: Weight, taken: Weight) Weight {
        return .{ .bytes = self.bytes -| taken.bytes, .parts = self.parts -| taken.parts, .skill_bytes = self.skill_bytes -| taken.skill_bytes };
    }

    pub fn plus(self: Weight, more: Weight) Weight {
        return .{ .bytes = self.bytes + more.bytes, .parts = self.parts + more.parts, .skill_bytes = self.skill_bytes + more.skill_bytes };
    }
};

pub const Queue = struct {
    oldest: ?Queued = null,
    second: ?u64 = null,
    count: u64 = 0,
    newest: u64 = 0,
    retry: bool = false,

    pub fn add(queue: *Queue, input: Queued) void {
        if (queue.oldest) |held| {
            if (input.admission < held.admission) {
                queue.second = held.admission;
                queue.oldest = input;
            } else if (queue.second == null or input.admission < queue.second.?) queue.second = input.admission;
        } else queue.oldest = input;
        queue.count += 1;
        queue.newest = @max(queue.newest, input.admission);
        queue.retry = queue.retry or input.retry;
    }

    fn batch(queue: *const Queue, oldest: Queued, facts: Facts) Selection {
        const turn = if (facts.turn) |active| active.id else null;
        if (oldest.retry) return .{ .first_admission = oldest.admission, .cutoff = oldest.admission, .next = queue.second, .selected = 1, .session_retry = true, .skills = 0, .turn = turn };
        return .{ .first_admission = oldest.admission, .cutoff = queue.newest, .next = null, .selected = queue.count, .session_retry = queue.retry, .skills = facts.waiting_skills, .weight = facts.waiting_weight, .turn = turn };
    }
};

pub const Selection = struct {
    first_admission: u64,
    cutoff: u64,
    next: ?u64,
    selected: u64,
    session_retry: bool,
    skills: u64,
    weight: Weight = .{},
    turn: ?u64,
};

pub const Input = union(Kind) {
    message: *const Queue,
    open_turn_message: *const Queue,
    tool_continuation: ?u64,

    pub fn of(kind: Kind, queue: *const Queue, waiting: ?u64) Input {
        return switch (kind) {
            .message => .{ .message = queue },
            .open_turn_message => .{ .open_turn_message = queue },
            .tool_continuation => .{ .tool_continuation = waiting },
        };
    }
};

pub fn choose(input: Input, admitted: bool, facts: Facts) ?Selection {
    if (!admitted) return null;
    const ready = readiness_rule.readiness(.{
        .provider = null,
        .importing = facts.importing,
        .queued = switch (input) {
            .message, .open_turn_message => |queue| if (queue.oldest) |oldest| oldest.admission else null,
            .tool_continuation => |waiting| waiting,
        },
        .turn = if (facts.turn) |turn| turn.state else null,
    }, .{});
    const batch_queue = switch (input) {
        .message => |queue| if (ready.message != null) queue else return null,
        .open_turn_message => |queue| if (ready.open_turn_message != null) queue else return null,
        .tool_continuation => {
            _ = ready.continuation orelse return null;
            const turn = facts.turn.?;
            return .{ .first_admission = turn.first_admission, .cutoff = turn.input_cutoff, .next = null, .selected = 0, .session_retry = false, .skills = 0, .turn = turn.id };
        },
    };
    return batch_queue.batch(batch_queue.oldest.?, facts);
}

pub const Preparation = struct { kind: ?Kind, pending: bool, ready: bool };

pub const Gate = union(enum) { yield, drop, wait, admit: Kind };

pub fn heldByPause(kind: ?Kind, turns_paused: bool) bool {
    return turns_paused and kind == .message;
}

pub fn gate(requested: Kind, preparation: Preparation, turns_paused: bool) Gate {
    if (preparation.pending) if (preparation.kind) |kind| {
        if ((kind == .tool_continuation) != (requested == .tool_continuation)) return .yield;
        if (heldByPause(kind, turns_paused)) return .drop;
        if (!preparation.ready) return .wait;
    };
    return .{ .admit = preparation.kind orelse requested };
}

const Fixture = struct {
    admitted: bool,
    facts: Facts,
    queue: Queue,
};

fn select(kind: Kind, picked: Fixture) ?Selection {
    const waiting = if (picked.queue.oldest) |oldest| oldest.admission else null;
    return choose(.of(kind, &picked.queue, waiting), picked.admitted, picked.facts);
}

fn queued(admission: u64) Queued {
    return .{ .admission = admission, .retry = false };
}

fn retried(admission: u64) Queued {
    return .{ .admission = admission, .retry = true };
}

fn picking(turn: ?Turn, inputs: []const Queued) Fixture {
    return pickingWithSkills(turn, inputs, 0);
}

fn pickingWithSkills(turn: ?Turn, inputs: []const Queued, skills: u64) Fixture {
    var picked: Fixture = .{ .admitted = true, .facts = .{ .importing = false, .turn = turn, .waiting_skills = skills }, .queue = .{} };
    for (inputs) |input| picked.queue.add(input);
    return picked;
}

fn openTurn(resolution: readiness_rule.Resolution) Turn {
    return .{ .id = 30, .first_admission = 2, .input_cutoff = 3, .state = .{
        .operation = 40,
        .continues = false,
        .selected = false,
        .retry_start = false,
        .responded = true,
        .current = .{ .own = true, .resolution = resolution, .retry_due_at_ms = null, .attempt_ordinal = 1, .proposals = 0, .calls = 0, .unanswered = 0, .unbound = 0 },
    } };
}

test "a message admission opens a Turn over every queued input, folded in any order, with the skills of all of them" {
    const picked = pickingWithSkills(null, &.{ queued(12), queued(10), queued(9) }, 3);
    const expected: Selection = .{ .first_admission = 9, .cutoff = 12, .next = null, .selected = 3, .session_retry = false, .skills = 3, .turn = null };
    try std.testing.expectEqual(@as(?Selection, expected), select(.message, picked));
    try std.testing.expectEqual(@as(?Selection, null), select(.open_turn_message, picked));
    try std.testing.expectEqual(@as(?Selection, null), select(.tool_continuation, picked));
    try std.testing.expectEqual(@as(?Selection, null), select(.message, picking(null, &.{})));
}

test "an oldest retry admission is taken alone, without the skills of the input it leaves waiting, and a later one joins the inputs before it" {
    const alone: Selection = .{ .first_admission = 9, .cutoff = 9, .next = 10, .selected = 1, .session_retry = true, .skills = 0, .turn = null };
    try std.testing.expectEqual(@as(?Selection, alone), select(.message, pickingWithSkills(null, &.{ queued(10), retried(9) }, 1)));
    try std.testing.expectEqual(@as(?Selection, alone), select(.message, pickingWithSkills(null, &.{ queued(12), retried(9), queued(10) }, 1)));
    try std.testing.expectEqual(@as(?Selection, alone), select(.message, pickingWithSkills(null, &.{ queued(10), queued(12), retried(9) }, 1)));
    var only = alone;
    only.next = null;
    try std.testing.expectEqual(@as(?Selection, only), select(.message, picking(null, &.{retried(9)})));
    const joined: Selection = .{ .first_admission = 10, .cutoff = 11, .next = null, .selected = 2, .session_retry = true, .skills = 1, .turn = null };
    try std.testing.expectEqual(@as(?Selection, joined), select(.message, pickingWithSkills(null, &.{ retried(11), queued(10) }, 1)));
}

test "a Session whose connection is not admitted or that imports takes nothing" {
    var continuing = openTurn(.unresolved);
    continuing.state.continues = true;
    for ([_]?Turn{ null, continuing }) |turn| {
        var unadmitted = picking(turn, &.{});
        unadmitted.admitted = false;
        var importing = picking(turn, &.{});
        importing.facts.importing = true;
        for ([_]Fixture{ unadmitted, importing }) |held| {
            var with_input = held;
            with_input.queue.add(queued(9));
            for (std.enums.values(Kind)) |kind| {
                try std.testing.expectEqual(@as(?Selection, null), select(kind, held));
                try std.testing.expectEqual(@as(?Selection, null), select(kind, with_input));
            }
        }
    }
}

test "queued input joins the open Turn once its current Operation continues with input, and not before" {
    const inputs = [_]Queued{ queued(9), queued(10) };
    const joined: Selection = .{ .first_admission = 9, .cutoff = 10, .next = null, .selected = 2, .session_retry = false, .skills = 0, .turn = 30 };
    const answered = picking(openTurn(.{ .resolved = .answer }), &inputs);
    try std.testing.expectEqual(@as(?Selection, joined), select(.message, answered));
    try std.testing.expectEqual(@as(?Selection, joined), select(.open_turn_message, answered));
    const running = picking(openTurn(.unresolved), &inputs);
    try std.testing.expectEqual(@as(?Selection, null), select(.message, running));
    try std.testing.expectEqual(@as(?Selection, null), select(.open_turn_message, running));
}

test "a continuation takes the open Turn's own input range, unless input waits for the Turn" {
    var turn = openTurn(.{ .resolved = .tool_proposals });
    turn.state.continues = true;
    const continued: Selection = .{ .first_admission = 2, .cutoff = 3, .next = null, .selected = 0, .session_retry = false, .skills = 0, .turn = 30 };
    try std.testing.expectEqual(@as(?Selection, continued), select(.tool_continuation, picking(turn, &.{})));
    try std.testing.expectEqual(@as(?Selection, null), select(.message, picking(turn, &.{})));
    try std.testing.expectEqual(@as(?Selection, null), select(.tool_continuation, picking(turn, &.{queued(9)})));
}

test "a picked retry continuation defers waiting input until the Turn has responded" {
    var turn = openTurn(.{ .resolved = .tool_proposals });
    turn.state.continues = true;
    turn.state.retry_start = true;
    turn.state.responded = false;
    const input: Input = .{ .tool_continuation = 9 };
    const continued = choose(input, true, .{ .importing = false, .turn = turn }).?;
    try std.testing.expectEqual(turn.input_cutoff, continued.cutoff);
    try std.testing.expectEqual(@as(u64, 0), continued.selected);
    turn.state.responded = true;
    try std.testing.expect(choose(input, true, .{ .importing = false, .turn = turn }) == null);
}

test "a pending model preparation gates admission: another kind yields, a paused Host drops a plain message, an unready one waits, and a ready one admits its own kind" {
    const Row = struct { requested: Kind, preparation: Preparation, paused: bool, gate: Gate };
    const idle: Preparation = .{ .kind = null, .pending = false, .ready = false };
    const rows = [_]Row{
        .{ .requested = .message, .preparation = idle, .paused = false, .gate = .{ .admit = .message } },
        .{ .requested = .open_turn_message, .preparation = idle, .paused = true, .gate = .{ .admit = .open_turn_message } },
        .{ .requested = .tool_continuation, .preparation = idle, .paused = false, .gate = .{ .admit = .tool_continuation } },
        .{ .requested = .tool_continuation, .preparation = .{ .kind = .message, .pending = false, .ready = false }, .paused = true, .gate = .{ .admit = .message } },
        .{ .requested = .message, .preparation = .{ .kind = .open_turn_message, .pending = false, .ready = true }, .paused = false, .gate = .{ .admit = .open_turn_message } },
        .{ .requested = .message, .preparation = .{ .kind = null, .pending = true, .ready = true }, .paused = true, .gate = .{ .admit = .message } },
        .{ .requested = .tool_continuation, .preparation = .{ .kind = .message, .pending = true, .ready = true }, .paused = false, .gate = .yield },
        .{ .requested = .tool_continuation, .preparation = .{ .kind = .open_turn_message, .pending = true, .ready = true }, .paused = true, .gate = .yield },
        .{ .requested = .message, .preparation = .{ .kind = .tool_continuation, .pending = true, .ready = false }, .paused = true, .gate = .yield },
        .{ .requested = .open_turn_message, .preparation = .{ .kind = .tool_continuation, .pending = true, .ready = true }, .paused = false, .gate = .yield },
        .{ .requested = .message, .preparation = .{ .kind = .message, .pending = true, .ready = true }, .paused = true, .gate = .drop },
        .{ .requested = .open_turn_message, .preparation = .{ .kind = .message, .pending = true, .ready = false }, .paused = true, .gate = .drop },
        .{ .requested = .open_turn_message, .preparation = .{ .kind = .open_turn_message, .pending = true, .ready = false }, .paused = true, .gate = .wait },
        .{ .requested = .tool_continuation, .preparation = .{ .kind = .tool_continuation, .pending = true, .ready = false }, .paused = true, .gate = .wait },
        .{ .requested = .message, .preparation = .{ .kind = .message, .pending = true, .ready = false }, .paused = false, .gate = .wait },
        .{ .requested = .open_turn_message, .preparation = .{ .kind = .message, .pending = true, .ready = true }, .paused = false, .gate = .{ .admit = .message } },
        .{ .requested = .message, .preparation = .{ .kind = .open_turn_message, .pending = true, .ready = true }, .paused = true, .gate = .{ .admit = .open_turn_message } },
        .{ .requested = .tool_continuation, .preparation = .{ .kind = .tool_continuation, .pending = true, .ready = true }, .paused = true, .gate = .{ .admit = .tool_continuation } },
    };
    for (rows) |row| try std.testing.expectEqual(row.gate, gate(row.requested, row.preparation, row.paused));
}

test "a paused Host holds only a plain message preparation" {
    const Row = struct { kind: ?Kind, paused: bool, held: bool };
    const rows = [_]Row{
        .{ .kind = .message, .paused = true, .held = true },
        .{ .kind = .message, .paused = false, .held = false },
        .{ .kind = .open_turn_message, .paused = true, .held = false },
        .{ .kind = .tool_continuation, .paused = true, .held = false },
        .{ .kind = null, .paused = true, .held = false },
        .{ .kind = null, .paused = false, .held = false },
    };
    for (rows) |row| try std.testing.expectEqual(row.held, heldByPause(row.kind, row.paused));
}

test "only a whole batch spends the waiting weight, even when it includes a later retry" {
    const weight: Weight = .{ .bytes = 17, .parts = 1, .skill_bytes = 23 };
    var first = picking(null, &.{ queued(10), retried(9) });
    first.facts.waiting_weight = weight;
    try std.testing.expectEqual(Weight{}, select(.message, first).?.weight);
    var later = picking(null, &.{ retried(11), queued(10) });
    later.facts.waiting_weight = weight;
    try std.testing.expectEqual(weight, select(.message, later).?.weight);
}
