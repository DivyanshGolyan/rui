const std = @import("std");
const readiness_rule = @import("readiness_rule.zig");

pub const Kind = enum { message, open_turn_message, tool_continuation };

pub const Lane = enum { message, tool_continuation };

pub fn lane(kind: Kind) Lane {
    return switch (kind) {
        .message, .open_turn_message => .message,
        .tool_continuation => .tool_continuation,
    };
}

pub const Facts = struct {
    importing: bool,
    owed: bool,
    turn: ?Turn,
};

pub const Turn = struct {
    id: u64,
    first_admission: u64,
    input_cutoff: u64,
    state: readiness_rule.Turn,
};

pub const Picked = struct {
    admitted: bool,
    facts: Facts,
    queue: Queue,
};

pub const Queued = struct {
    admission: u64,
    retry: bool,
    skills: u64,
};

pub const Queue = struct {
    oldest: ?Queued = null,
    count: u64 = 0,
    newest: u64 = 0,
    retry: bool = false,
    skills: u64 = 0,

    pub fn add(queue: *Queue, input: Queued) void {
        if (queue.oldest) |held| {
            if (input.admission < held.admission) queue.oldest = input;
        } else queue.oldest = input;
        queue.count += 1;
        queue.newest = @max(queue.newest, input.admission);
        queue.retry = queue.retry or input.retry;
        queue.skills += input.skills;
    }

    fn batch(queue: *const Queue, oldest: Queued, turn: ?u64) Selection {
        if (oldest.retry) return .{ .first_admission = oldest.admission, .cutoff = oldest.admission, .selected = 1, .session_retry = true, .skills = oldest.skills, .turn = turn };
        return .{ .first_admission = oldest.admission, .cutoff = queue.newest, .selected = queue.count, .session_retry = queue.retry, .skills = queue.skills, .turn = turn };
    }
};

pub const Selection = struct {
    first_admission: u64,
    cutoff: u64,
    selected: u64,
    session_retry: bool,
    skills: u64,
    turn: ?u64,
};

pub fn select(kind: Kind, picked: Picked) ?Selection {
    if (!picked.admitted) return null;
    const oldest = picked.queue.oldest;
    const ready = readiness_rule.readiness(.{
        .provider = null,
        .importing = picked.facts.importing,
        .owed = picked.facts.owed,
        .queued = if (oldest) |input| input.admission else null,
        .turn = if (picked.facts.turn) |turn| turn.state else null,
    }, .{});
    const taken = switch (kind) {
        .message => ready.message,
        .open_turn_message => ready.open_turn_message,
        .tool_continuation => {
            _ = ready.continuation orelse return null;
            const turn = picked.facts.turn.?;
            return .{ .first_admission = turn.first_admission, .cutoff = turn.input_cutoff, .selected = 0, .session_retry = false, .skills = 0, .turn = turn.id };
        },
    };
    _ = taken orelse return null;
    return picked.queue.batch(oldest.?, if (picked.facts.turn) |turn| turn.id else null);
}

pub const Preparation = struct { kind: ?Kind, pending: bool, ready: bool };

pub const Gate = union(enum) { yield, drop, wait, admit: Kind };

pub fn heldByPause(kind: ?Kind, turns_paused: bool) bool {
    return turns_paused and kind == .message;
}

pub fn gate(requested: Kind, preparation: Preparation, turns_paused: bool) Gate {
    if (preparation.pending) if (preparation.kind) |kind| {
        if (lane(kind) != lane(requested)) return .yield;
        if (heldByPause(kind, turns_paused)) return .drop;
        if (!preparation.ready) return .wait;
    };
    return .{ .admit = preparation.kind orelse requested };
}

fn queued(admission: u64, skills: u64) Queued {
    return .{ .admission = admission, .retry = false, .skills = skills };
}

fn retried(admission: u64, skills: u64) Queued {
    return .{ .admission = admission, .retry = true, .skills = skills };
}

fn picking(turn: ?Turn, inputs: []const Queued) Picked {
    var picked: Picked = .{ .admitted = true, .facts = .{ .importing = false, .owed = false, .turn = turn }, .queue = .{} };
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

test "a message admission opens a Turn over every queued input, folded in any order, with each input's skills" {
    const picked = picking(null, &.{ queued(12, 1), queued(10, 0), queued(9, 2) });
    const expected: Selection = .{ .first_admission = 9, .cutoff = 12, .selected = 3, .session_retry = false, .skills = 3, .turn = null };
    try std.testing.expectEqual(@as(?Selection, expected), select(.message, picked));
    try std.testing.expectEqual(@as(?Selection, null), select(.open_turn_message, picked));
    try std.testing.expectEqual(@as(?Selection, null), select(.tool_continuation, picked));
    try std.testing.expectEqual(@as(?Selection, null), select(.message, picking(null, &.{})));
}

test "an oldest retry admission is taken alone, and a later one joins the inputs before it" {
    const alone: Selection = .{ .first_admission = 9, .cutoff = 9, .selected = 1, .session_retry = true, .skills = 4, .turn = null };
    try std.testing.expectEqual(@as(?Selection, alone), select(.message, picking(null, &.{ queued(10, 1), retried(9, 4) })));
    const joined: Selection = .{ .first_admission = 10, .cutoff = 11, .selected = 2, .session_retry = true, .skills = 5, .turn = null };
    try std.testing.expectEqual(@as(?Selection, joined), select(.message, picking(null, &.{ retried(11, 4), queued(10, 1) })));
}

test "a Session whose connection is not admitted, that imports, or that is owed a stop takes nothing" {
    var continuing = openTurn(.unresolved);
    continuing.state.continues = true;
    for ([_]?Turn{ null, continuing }) |turn| {
        var unadmitted = picking(turn, &.{});
        unadmitted.admitted = false;
        var importing = picking(turn, &.{});
        importing.facts.importing = true;
        var owed = picking(turn, &.{});
        owed.facts.owed = true;
        for ([_]Picked{ unadmitted, importing, owed }) |held| {
            var with_input = held;
            with_input.queue.add(queued(9, 0));
            for (std.enums.values(Kind)) |kind| {
                try std.testing.expectEqual(@as(?Selection, null), select(kind, held));
                try std.testing.expectEqual(@as(?Selection, null), select(kind, with_input));
            }
        }
    }
}

test "queued input joins the open Turn once its current Operation continues with input, and not before" {
    const inputs = [_]Queued{ queued(9, 0), queued(10, 0) };
    const joined: Selection = .{ .first_admission = 9, .cutoff = 10, .selected = 2, .session_retry = false, .skills = 0, .turn = 30 };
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
    const continued: Selection = .{ .first_admission = 2, .cutoff = 3, .selected = 0, .session_retry = false, .skills = 0, .turn = 30 };
    try std.testing.expectEqual(@as(?Selection, continued), select(.tool_continuation, picking(turn, &.{})));
    try std.testing.expectEqual(@as(?Selection, null), select(.message, picking(turn, &.{})));
    try std.testing.expectEqual(@as(?Selection, null), select(.tool_continuation, picking(turn, &.{queued(9, 0)})));
}

test "a plain or open-Turn message shares the message lane, and a tool continuation has its own" {
    const Row = struct { kind: Kind, lane: Lane };
    const rows = [_]Row{
        .{ .kind = .message, .lane = .message },
        .{ .kind = .open_turn_message, .lane = .message },
        .{ .kind = .tool_continuation, .lane = .tool_continuation },
    };
    try std.testing.expectEqual(std.enums.values(Kind).len, rows.len);
    for (rows) |row| try std.testing.expectEqual(row.lane, lane(row.kind));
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
