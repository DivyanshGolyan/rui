const Weight = @import("admission_rule.zig").Weight;
const std = @import("std");
const obligation_rule = @import("obligation_rule.zig");
const readiness_rule = @import("readiness_rule.zig");
const turn_policy = @import("turn_policy.zig");

pub const Pending = struct {
    instructions: u64 = 0,
    instructions_bytes: u64 = 0,
    agents_md: u64 = 0,
    agents_md_bytes: u64 = 0,
};

pub const State = struct {
    pending: Pending = .{},
    at_base: bool = false,
    turn: ?Turn = null,
    open_actions: u64 = 0,
    unattempted: u64 = 0,
    queue: ?Queue = null,
    tree: bool = false,

    pub const idle: State = .{};
    pub const in_tree: State = .{ .tree = true };
};

pub const Queue = struct { first: u64, last: u64, at: ?Admitted = null, skills: u64 = 0, weight: Weight = .{} };

pub const Admitted = struct { first: u64, earliest: u64 };

pub const Turn = struct {
    id: u64,
    first_admission: u64,
    input_cutoff: u64,
    facts: readiness_rule.Turn,
    admitted: ?u64 = null,
};

pub const Event = union(enum) {
    turn_opened: struct { turn: u64, first_admission: u64, input_cutoff: u64, operation: u64, retry_start: bool },
    turn_continued: struct { input_cutoff: u64, operation: u64 },
    turn_closed,
    operation_opened: struct { turn: u64, operation: u64, response: bool },
    attempt_started: struct { operation: u64, attempt_ordinal: u64 },
    retry_scheduled: struct { operation: u64, due_at_ms: u64 },
    resolved: struct { operation: u64, code: ?turn_policy.Resolution },
    call_proposed: struct { operation: u64 },
    call_recorded: struct { operation: u64, rejected: bool },
    call_bound: struct { operation: u64 },
    call_answered: struct { operation: u64, background: bool, attempted: bool, count: u64 = 1 },
    action_attempted,
    action_offered_again,
    call_backgrounded: struct { operation: u64 },
    continuation_recorded: struct { turn: u64 },
    turn_selected: struct { turn: u64 },
    input_admitted: struct { admission: u64, at: u64, skills: u64 = 0, weight: Weight = .{} },
    instructions_added: u64,
    agents_md_added: u64,
    context_projected,
    context_advanced,
    compacted: struct { unchanged: bool },
    child_started,
    inputs_taken: struct { through: u64, next: ?u64, skills: u64 = 0, weight: Weight = .{} },
};

pub fn proposed(operation: u64, call: bool) ?Event {
    return if (call) .{ .call_proposed = .{ .operation = operation } } else null;
}

pub fn transition(state: State, event: Event) State {
    var next = state;
    switch (event) {
        .turn_opened => |opened| next.turn = .{
            .id = opened.turn,
            .first_admission = opened.first_admission,
            .input_cutoff = opened.input_cutoff,
            .facts = .{ .operation = opened.operation, .continues = false, .selected = false, .retry_start = opened.retry_start, .responded = false, .current = null },
            .admitted = firstAdmitted(state.queue, opened.first_admission),
        },
        .turn_continued => |continued| if (next.turn) |*turn| {
            turn.input_cutoff = continued.input_cutoff;
            turn.facts.operation = continued.operation;
            turn.facts.continues = false;
            turn.facts.current = null;
        },
        .turn_closed => next.turn = null,
        .operation_opened => |opened| if (next.turn) |*turn| if (turn.id == opened.turn) {
            if (opened.response) turn.facts.responded = true;
            if (turn.facts.operation == opened.operation) turn.facts.current = .{
                .own = true,
                .resolution = .unresolved,
                .retry_due_at_ms = 0,
                .attempt_ordinal = 1,
                .proposals = 0,
                .calls = 0,
                .unanswered = 0,
                .unbound = 0,
            };
        },
        .attempt_started => |started| if (currentOf(&next, started.operation)) |current| {
            current.attempt_ordinal = started.attempt_ordinal;
            current.retry_due_at_ms = 0;
        },
        .retry_scheduled => |scheduled| if (currentOf(&next, scheduled.operation)) |current| {
            current.retry_due_at_ms = scheduled.due_at_ms;
        },
        .resolved => |resolved| if (currentOf(&next, resolved.operation)) |current| {
            current.resolution = .{ .resolved = resolved.code };
            current.retry_due_at_ms = null;
        },
        .call_proposed => |call| if (currentOf(&next, call.operation)) |current| {
            current.proposals += 1;
            current.unanswered += 1;
            current.unbound += 1;
        },
        .call_recorded => |recorded| if (currentOf(&next, recorded.operation)) |current| {
            current.calls += 1;
            if (recorded.rejected) {
                current.unanswered -|= 1;
                current.unbound -|= 1;
            }
        },
        .call_bound => |bound| {
            next.open_actions += 1;
            next.unattempted += 1;
            if (currentOf(&next, bound.operation)) |current| current.unbound -|= 1;
        },
        .call_answered => |call| {
            next.open_actions -|= call.count;
            if (!call.attempted) next.unattempted -|= call.count;
            if (!call.background) if (currentOf(&next, call.operation)) |current| {
                current.unanswered -|= call.count;
            };
        },
        .action_attempted => next.unattempted -|= 1,
        .action_offered_again => next.unattempted += 1,
        .call_backgrounded => |call| if (currentOf(&next, call.operation)) |current| {
            current.unanswered -|= 1;
        },
        .continuation_recorded => |recorded| if (next.turn) |*turn| if (turn.id == recorded.turn) {
            if (turn.facts.current) |current| {
                if (readiness_rule.continuesWithoutInput(current)) turn.facts.continues = true;
            }
        },
        .turn_selected => |selected| if (next.turn) |*turn| if (turn.id == selected.turn) {
            turn.facts.selected = true;
        },
        .input_admitted => |admitted| next.queue = if (next.queue) |queue| .{
            .first = @min(queue.first, admitted.admission),
            .last = @max(queue.last, admitted.admission),
            .at = if (queue.at) |at| .{
                .first = if (admitted.admission < queue.first) admitted.at else at.first,
                .earliest = @min(at.earliest, admitted.at),
            } else null,
            .skills = queue.skills + admitted.skills,
            .weight = queue.weight.plus(admitted.weight),
        } else .{ .first = admitted.admission, .last = admitted.admission, .at = .{ .first = admitted.at, .earliest = admitted.at }, .skills = admitted.skills, .weight = admitted.weight },
        .inputs_taken => |taken| next.queue = if (taken.next) |first| .{
            .first = first,
            .last = if (next.queue) |queue| queue.last else first,
            .skills = if (next.queue) |queue| queue.skills -| taken.skills else 0,
            .weight = if (next.queue) |queue| queue.weight.minus(taken.weight) else .{},
        } else null,
        .instructions_added => |bytes| {
            next.pending.instructions += 1;
            next.pending.instructions_bytes += bytes;
        },
        .agents_md_added => |bytes| {
            next.pending.agents_md += 1;
            next.pending.agents_md_bytes += bytes;
        },
        .context_projected => next.pending = .{},
        .context_advanced => next.at_base = false,
        .compacted => |base| next.at_base = base.unchanged,
        .child_started => next.tree = true,
    }
    return next;
}

fn firstAdmitted(queue: ?Queue, first_admission: u64) ?u64 {
    const held = queue orelse return null;
    const at = held.at orelse return null;
    return if (held.first == first_admission) at.first else null;
}

pub const Owed = struct { since: ?u64 };

pub fn owed(state: State) ?Owed {
    if (state.tree) return null;
    const turn: ?u64 = if (state.turn) |turn| turn.admitted orelse return null else null;
    const queued: ?u64 = if (state.queue) |queue| (queue.at orelse return null).earliest else null;
    return .{ .since = obligation_rule.since(.{ .open_turn = turn, .queued_input = queued }) };
}

pub fn agrees(stored: State, derived: State) bool {
    var known = derived;
    known.tree = known.tree or stored.tree;
    if (stored.queue) |queue| if (queue.at == null) if (known.queue) |*held| {
        held.at = null;
    };
    if (stored.turn) |turn| if (turn.admitted == null) if (known.turn) |*held| {
        held.admitted = null;
    };
    return std.meta.eql(stored, known);
}

pub fn knows(state: State, event: Event) bool {
    const taken = switch (event) {
        .inputs_taken => |taken| taken,
        else => return true,
    };
    const first = taken.next orelse return if (state.queue) |queue| queue.last <= taken.through else true;
    const queue = state.queue orelse return false;
    return taken.through < first and first <= queue.last;
}

pub fn waitingActions(state: ?State) ?bool {
    return if (state) |known| known.unattempted != 0 else null;
}

fn currentOf(state: *State, operation: u64) ?*readiness_rule.Current {
    const turn = if (state.turn) |*turn| turn else return null;
    if (turn.facts.operation != operation) return null;
    return if (turn.facts.current) |*current| current else null;
}

pub const Claim = union(enum) {
    unread,
    unread_moved,
    underived,
    folded: Folded,
    forgotten,
    derived: State,

    pub const Folded = struct { stored: State, state: State };

    pub const Change = union(enum) { stated: Event, derived: State };

    pub const Write = union(enum) { keep, set: State, unknown };

    pub fn of(read: bool, stored: ?State) Claim {
        if (!read) return .unread;
        const state = stored orelse return .underived;
        return .{ .folded = .{ .stored = state, .state = state } };
    }

    pub fn after(claim: Claim, change: Change) Claim {
        return switch (change) {
            .derived => |state| switch (claim) {
                .folded => |folded| .{ .folded = .{ .stored = folded.stored, .state = state } },
                else => .{ .derived = state },
            },
            .stated => |event| switch (claim) {
                .unread => .unread_moved,
                .folded => |folded| if (knows(folded.state, event)) .{ .folded = .{ .stored = folded.stored, .state = transition(folded.state, event) } } else .forgotten,
                .derived => |state| if (knows(state, event)) .{ .derived = transition(state, event) } else .forgotten,
                .unread_moved, .underived, .forgotten => claim,
            },
        };
    }

    pub fn continues(claim: Claim, turn: u64) ?bool {
        const state = switch (claim) {
            .folded => |folded| folded.state,
            .derived => |state| state,
            .unread, .unread_moved, .underived, .forgotten => return null,
        };
        const open = state.turn orelse return false;
        return open.id == turn and open.facts.continues;
    }

    pub fn waitingActions(claim: Claim) ?bool {
        return switch (claim) {
            .folded => |folded| folded.state.unattempted != 0,
            .derived => |state| state.unattempted != 0,
            .unread, .unread_moved, .underived, .forgotten => null,
        };
    }

    pub fn inputWaiting(claim: Claim) ?bool {
        return switch (claim) {
            .folded => |folded| folded.state.queue != null,
            .derived => |state| state.queue != null,
            .unread, .unread_moved, .underived, .forgotten => null,
        };
    }

    pub fn group(claim: Claim, operation: u64) ?Group {
        const state = switch (claim) {
            .folded => |folded| folded.state,
            .derived => |state| state,
            .unread, .unread_moved, .underived, .forgotten => return null,
        };
        const turn = state.turn orelse return null;
        if (turn.facts.operation != operation) return null;
        const current = turn.facts.current orelse return null;
        const tool_proposals = switch (current.resolution) {
            .unresolved => false,
            .resolved => |code| code == .tool_proposals,
        };
        return if (tool_proposals and readiness_rule.continuesWithoutInput(current)) .{ .closed = turn.id } else .open;
    }

    pub fn write(claim: Claim) Write {
        return switch (claim) {
            .unread => .keep,
            .unread_moved, .underived, .forgotten => .unknown,
            .folded => |folded| if (std.meta.eql(folded.state, folded.stored)) .keep else .{ .set = folded.state },
            .derived => |state| .{ .set = state },
        };
    }
};

pub const Group = union(enum) { open, closed: u64 };

pub const Open = struct {
    turn_id: ?u64,
    call_id: ?u64,
    continues: bool = false,
    queue_first: ?u64 = null,

    pub const none: Open = .{ .turn_id = null, .call_id = null };
};

pub const detail = struct {
    pub const version = 3;
    pub const max_bytes = 768;
    pub const idle_text = "{\"v\":3}";
    pub const tree_text = "{\"v\":3,\"tree\":true}";

    pub const Bytes = struct {
        buffer: [max_bytes]u8 = undefined,
        len: usize = 0,

        pub fn slice(bytes: *const Bytes) []const u8 {
            return bytes.buffer[0..bytes.len];
        }
    };

    pub fn encode(state: State) Bytes {
        var out: Bytes = .{};
        var writer: std.Io.Writer = .fixed(&out.buffer);
        write(state, &writer) catch unreachable;
        out.len = writer.end;
        return out;
    }

    fn write(state: State, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{{\"v\":{d}", .{version});
        if (state.tree) try w.writeAll(",\"tree\":true");
        if (state.open_actions != 0) try w.print(",\"open_actions\":{d}", .{state.open_actions});
        if (state.unattempted != 0) try w.print(",\"unattempted\":{d}", .{state.unattempted});
        if (state.queue) |queue| {
            try w.print(",\"queue\":[{d},{d},{d},{d},{d},{d},", .{ queue.first, queue.last, queue.skills, queue.weight.bytes, queue.weight.parts, queue.weight.skill_bytes });
            if (queue.at) |at| try w.print("{d},{d}]", .{ at.first, at.earliest }) else try w.writeAll("null,null]");
        }
        if (state.at_base) try w.writeAll(",\"at_base\":true");
        const pending = state.pending;
        if (!std.meta.eql(pending, Pending{})) try w.print(",\"pending\":[{d},{d},{d},{d}]", .{ pending.instructions, pending.instructions_bytes, pending.agents_md, pending.agents_md_bytes });
        if (state.turn) |turn| {
            const facts = turn.facts;
            try w.print(",\"open\":[{d},{d},{d},{d},{},{},{},{},", .{
                turn.id, turn.first_admission, turn.input_cutoff, facts.operation, facts.continues, facts.selected, facts.retry_start, facts.responded,
            });
            if (turn.admitted) |at| try w.print("{d},", .{at}) else try w.writeAll("null,");
            if (facts.current) |current| {
                try w.print("[\"{s}\",", .{resolutionName(current.resolution)});
                if (current.retry_due_at_ms) |due| try w.print("{d},", .{due}) else try w.writeAll("null,");
                try w.print("{d},{d},{d},{d},{d}]", .{
                    current.attempt_ordinal, current.proposals, current.calls, current.unanswered, current.unbound,
                });
            } else try w.writeAll("null");
            try w.writeAll("]");
        }
        try w.writeAll("}");
    }

    const Id = u63;
    const Time = u63;
    const Count = u48;

    const Stored = struct {
        v: u64,
        tree: bool = false,
        open_actions: Count = 0,
        unattempted: Count = 0,
        queue: ?struct { ?Id, ?Id, ?Count, ?Count, ?Count, ?Count, ?Time, ?Time } = null,
        pending: ?[4]Count = null,
        at_base: bool = false,
        open: ?struct { Id, Id, Id, Id, bool, bool, bool, bool, ?Time, ?struct { []const u8, ?Time, Count, Count, Count, Count, Count } } = null,
        turn: ?struct {
            id: Id,
            first_admission: Id,
            input_cutoff: Id,
            operation: Id,
            continues: bool,
            selected: bool,
            retry_start: bool,
            responded: bool,
            admitted_at: ?Time = null,
            current: ?struct {
                resolution: []const u8,
                retry_due_at_ms: ?Time = null,
                attempt: Count,
                proposals: Count,
                calls: Count,
                unanswered: Count,
                unbound: Count,
            } = null,
        } = null,
    };

    pub fn decode(text: []const u8) ?State {
        if (text.len > max_bytes) return null;
        var scratch: [2 * max_bytes]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
        var stored = std.json.parseFromSliceLeaky(Stored, fixed.allocator(), text, .{}) catch return null;
        if (stored.v != version) return null;
        var state: State = .{ .at_base = stored.at_base, .open_actions = stored.open_actions, .unattempted = stored.unattempted, .tree = stored.tree };
        if (stored.queue) |queue| {
            const first_id, const last_id, const skills, const bytes, const parts, const skill_bytes, const first_at, const earliest_at = queue;
            const first = first_id orelse return null;
            const last = last_id orelse return null;
            if (first == 0 or first > last or (first_at == null) != (earliest_at == null)) return null;
            state.queue = .{
                .first = first,
                .last = last,
                .skills = skills orelse return null,
                .weight = .{ .bytes = bytes orelse return null, .parts = parts orelse return null, .skill_bytes = skill_bytes orelse return null },
                .at = if (first_at) |at| .{ .first = at, .earliest = earliest_at.? } else null,
            };
        }
        if (stored.pending) |pending| {
            const instructions, const instructions_bytes, const agents_md, const agents_md_bytes = pending;
            state.pending = .{ .instructions = instructions, .instructions_bytes = instructions_bytes, .agents_md = agents_md, .agents_md_bytes = agents_md_bytes };
        }
        if (stored.open) |open| {
            if (stored.turn != null) return null;
            const id, const first, const cutoff, const operation, const continues, const selected, const retry_start, const responded, const admitted, const current = open;
            stored.turn = .{
                .id = id,
                .first_admission = first,
                .input_cutoff = cutoff,
                .operation = operation,
                .continues = continues,
                .selected = selected,
                .retry_start = retry_start,
                .responded = responded,
                .admitted_at = admitted,
                .current = if (current) |values| blk: {
                    const resolution, const due, const attempt, const proposals, const calls, const unanswered, const unbound = values;
                    break :blk .{ .resolution = resolution, .retry_due_at_ms = due, .attempt = attempt, .proposals = proposals, .calls = calls, .unanswered = unanswered, .unbound = unbound };
                } else null,
            };
        }
        if (stored.turn) |turn| state.turn = if (turn.id == 0 or turn.operation == 0 or turn.first_admission == 0 or turn.first_admission > turn.input_cutoff) return null else .{
            .id = turn.id,
            .first_admission = turn.first_admission,
            .input_cutoff = turn.input_cutoff,
            .admitted = if (turn.admitted_at) |at| at else null,
            .facts = .{
                .operation = turn.operation,
                .continues = turn.continues,
                .selected = turn.selected,
                .retry_start = turn.retry_start,
                .responded = turn.responded,
                .current = if (turn.current) |current| .{
                    .own = true,
                    .resolution = resolutionOf(current.resolution) orelse return null,
                    .retry_due_at_ms = if (current.retry_due_at_ms) |due| due else null,
                    .attempt_ordinal = current.attempt,
                    .proposals = current.proposals,
                    .calls = current.calls,
                    .unanswered = current.unanswered,
                    .unbound = current.unbound,
                } else null,
            },
        };
        return state;
    }

    fn resolutionName(resolution: readiness_rule.Resolution) []const u8 {
        return switch (resolution) {
            .unresolved => "unresolved",
            .resolved => |code| if (code) |known| @tagName(known) else "other",
        };
    }

    fn resolutionOf(name: []const u8) ?readiness_rule.Resolution {
        if (std.mem.eql(u8, name, "unresolved")) return .unresolved;
        if (std.mem.eql(u8, name, "other")) return .{ .resolved = null };
        return .{ .resolved = turn_policy.Resolution.parse(name) orelse return null };
    }
};

pub fn openOf(state: State) Open {
    const queue_first = if (state.queue) |queue| queue.first else null;
    const turn = state.turn orelse return .{ .turn_id = null, .call_id = null, .queue_first = queue_first };
    const calling = if (turn.facts.current) |current| current.resolution == .unresolved else false;
    return .{ .turn_id = turn.id, .call_id = if (calling) turn.facts.operation else null, .continues = turn.facts.continues, .queue_first = queue_first };
}

fn openState() State {
    return transition(
        transition(State.idle, .{ .turn_opened = .{ .turn = 5, .first_admission = 3, .input_cutoff = 4, .operation = 40, .retry_start = false } }),
        .{ .operation_opened = .{ .turn = 5, .operation = 40, .response = true } },
    );
}

fn currentFacts(state: State) readiness_rule.Current {
    return state.turn.?.facts.current.?;
}

test "a Turn opens on its Operation, which starts unresolved at its first attempt once its row is written" {
    const named = transition(State.idle, .{ .turn_opened = .{ .turn = 5, .first_admission = 3, .input_cutoff = 4, .operation = 40, .retry_start = true } });
    try std.testing.expectEqual(@as(?readiness_rule.Current, null), named.turn.?.facts.current);
    try std.testing.expect(named.turn.?.facts.retry_start);
    const state = openState();
    const current = currentFacts(state);
    try std.testing.expect(current.resolution == .unresolved);
    try std.testing.expectEqual(@as(?u64, 0), current.retry_due_at_ms);
    try std.testing.expectEqual(@as(u64, 1), current.attempt_ordinal);
    try std.testing.expect(state.turn.?.facts.responded);
    const compaction = transition(named, .{ .operation_opened = .{ .turn = 5, .operation = 40, .response = false } });
    try std.testing.expect(!compaction.turn.?.facts.responded);
    try std.testing.expectEqual(@as(?Turn, null), transition(state, .turn_closed).turn);
}

test "Turn and Operation events for another Turn or another Operation leave the state as it was" {
    const state = openState();
    const others = [_]Event{
        .{ .operation_opened = .{ .turn = 6, .operation = 40, .response = true } },
        .{ .attempt_started = .{ .operation = 41, .attempt_ordinal = 2 } },
        .{ .retry_scheduled = .{ .operation = 41, .due_at_ms = 9 } },
        .{ .resolved = .{ .operation = 41, .code = .answer } },
        .{ .call_proposed = .{ .operation = 41 } },
        .{ .call_recorded = .{ .operation = 41, .rejected = false } },
        .{ .call_backgrounded = .{ .operation = 41 } },
        .{ .continuation_recorded = .{ .turn = 6 } },
        .{ .turn_selected = .{ .turn = 6 } },
    };
    for (others) |event| try std.testing.expectEqual(state, transition(state, event));
    for (others) |event| try std.testing.expectEqual(State.idle, transition(State.idle, event));
}

test "attempts, retries and resolutions move the current Operation" {
    var state = transition(openState(), .{ .retry_scheduled = .{ .operation = 40, .due_at_ms = 900 } });
    try std.testing.expectEqual(@as(?u64, 900), currentFacts(state).retry_due_at_ms);
    state = transition(state, .{ .attempt_started = .{ .operation = 40, .attempt_ordinal = 2 } });
    try std.testing.expectEqual(@as(?u64, 0), currentFacts(state).retry_due_at_ms);
    try std.testing.expectEqual(@as(u64, 2), currentFacts(state).attempt_ordinal);
    state = transition(state, .{ .resolved = .{ .operation = 40, .code = null } });
    try std.testing.expectEqual(@as(?u64, null), currentFacts(state).retry_due_at_ms);
    try std.testing.expectEqual(readiness_rule.Resolution{ .resolved = null }, currentFacts(state).resolution);
}

test "proposed calls count until each is rejected, or bound and answered in the foreground" {
    const Step = struct { event: Event, proposals: u64, calls: u64, unanswered: u64, unbound: u64 };
    const steps = [_]Step{
        .{ .event = .{ .call_proposed = .{ .operation = 40 } }, .proposals = 1, .calls = 0, .unanswered = 1, .unbound = 1 },
        .{ .event = .{ .call_proposed = .{ .operation = 40 } }, .proposals = 2, .calls = 0, .unanswered = 2, .unbound = 2 },
        .{ .event = .{ .call_recorded = .{ .operation = 40, .rejected = true } }, .proposals = 2, .calls = 1, .unanswered = 1, .unbound = 1 },
        .{ .event = .{ .call_recorded = .{ .operation = 40, .rejected = false } }, .proposals = 2, .calls = 2, .unanswered = 1, .unbound = 1 },
        .{ .event = .{ .call_bound = .{ .operation = 40 } }, .proposals = 2, .calls = 2, .unanswered = 1, .unbound = 0 },
        .{ .event = .{ .call_answered = .{ .operation = 40, .background = true, .attempted = true } }, .proposals = 2, .calls = 2, .unanswered = 1, .unbound = 0 },
        .{ .event = .{ .call_answered = .{ .operation = 40, .background = false, .attempted = true } }, .proposals = 2, .calls = 2, .unanswered = 0, .unbound = 0 },
        .{ .event = .{ .call_proposed = .{ .operation = 40 } }, .proposals = 3, .calls = 2, .unanswered = 1, .unbound = 1 },
        .{ .event = .{ .call_proposed = .{ .operation = 40 } }, .proposals = 4, .calls = 2, .unanswered = 2, .unbound = 2 },
        .{ .event = .{ .call_answered = .{ .operation = 40, .background = true, .attempted = true, .count = 2 } }, .proposals = 4, .calls = 2, .unanswered = 2, .unbound = 2 },
        .{ .event = .{ .call_answered = .{ .operation = 40, .background = false, .attempted = true, .count = 2 } }, .proposals = 4, .calls = 2, .unanswered = 0, .unbound = 2 },
    };
    var state = openState();
    for (steps) |step| {
        state = transition(state, step.event);
        const current = currentFacts(state);
        try std.testing.expectEqual(step.proposals, current.proposals);
        try std.testing.expectEqual(step.calls, current.calls);
        try std.testing.expectEqual(step.unanswered, current.unanswered);
        try std.testing.expectEqual(step.unbound, current.unbound);
    }
}

test "a Session counts its Actions from binding to resolution and its unattempted ones until a first attempt, through the Turn's end" {
    const Step = struct { event: Event, open_actions: u64, unattempted: u64, unanswered: ?u64 };
    const steps = [_]Step{
        .{ .event = .{ .call_proposed = .{ .operation = 40 } }, .open_actions = 0, .unattempted = 0, .unanswered = 1 },
        .{ .event = .{ .call_proposed = .{ .operation = 40 } }, .open_actions = 0, .unattempted = 0, .unanswered = 2 },
        .{ .event = .{ .call_proposed = .{ .operation = 40 } }, .open_actions = 0, .unattempted = 0, .unanswered = 3 },
        .{ .event = .{ .call_bound = .{ .operation = 40 } }, .open_actions = 1, .unattempted = 1, .unanswered = 3 },
        .{ .event = .{ .call_bound = .{ .operation = 40 } }, .open_actions = 2, .unattempted = 2, .unanswered = 3 },
        .{ .event = .{ .call_bound = .{ .operation = 40 } }, .open_actions = 3, .unattempted = 3, .unanswered = 3 },
        .{ .event = .action_attempted, .open_actions = 3, .unattempted = 2, .unanswered = 3 },
        .{ .event = .action_attempted, .open_actions = 3, .unattempted = 1, .unanswered = 3 },
        .{ .event = .action_offered_again, .open_actions = 3, .unattempted = 2, .unanswered = 3 },
        .{ .event = .action_attempted, .open_actions = 3, .unattempted = 1, .unanswered = 3 },
        .{ .event = .{ .call_backgrounded = .{ .operation = 40 } }, .open_actions = 3, .unattempted = 1, .unanswered = 2 },
        .{ .event = .{ .call_answered = .{ .operation = 40, .background = false, .attempted = true } }, .open_actions = 2, .unattempted = 1, .unanswered = 1 },
        .{ .event = .{ .call_answered = .{ .operation = 41, .background = false, .attempted = false } }, .open_actions = 1, .unattempted = 0, .unanswered = 1 },
        .{ .event = .turn_closed, .open_actions = 1, .unattempted = 0, .unanswered = null },
        .{ .event = .{ .call_answered = .{ .operation = 40, .background = true, .attempted = true } }, .open_actions = 0, .unattempted = 0, .unanswered = null },
        .{ .event = .{ .call_answered = .{ .operation = 40, .background = true, .attempted = false, .count = 2 } }, .open_actions = 0, .unattempted = 0, .unanswered = null },
    };
    var state = openState();
    for (steps) |step| {
        state = transition(state, step.event);
        try std.testing.expectEqual(step.open_actions, state.open_actions);
        try std.testing.expectEqual(step.unattempted, state.unattempted);
        try std.testing.expectEqual(step.unanswered, if (state.turn) |turn| turn.facts.current.?.unanswered else null);
    }
    try std.testing.expectEqual(State.idle, state);
}

test "a continuation is recorded only when the current Operation continues without input, and a new Operation clears it" {
    const Case = struct { code: ?turn_policy.Resolution, continues: bool };
    const cases = [_]Case{
        .{ .code = .answer, .continues = true },
        .{ .code = .compacted, .continues = true },
        .{ .code = .context_overflow, .continues = true },
        .{ .code = .interrupted, .continues = false },
        .{ .code = .superseded, .continues = false },
        .{ .code = .tool_proposals, .continues = false },
        .{ .code = null, .continues = false },
    };
    for (cases) |case| {
        const resolved = transition(openState(), .{ .resolved = .{ .operation = 40, .code = case.code } });
        const recorded = transition(resolved, .{ .continuation_recorded = .{ .turn = 5 } });
        try std.testing.expectEqual(case.continues, recorded.turn.?.facts.continues);
        const moved = transition(recorded, .{ .turn_continued = .{ .input_cutoff = 9, .operation = 41 } });
        try std.testing.expect(!moved.turn.?.facts.continues);
        try std.testing.expectEqual(@as(?readiness_rule.Current, null), moved.turn.?.facts.current);
        try std.testing.expectEqual(@as(u64, 9), moved.turn.?.input_cutoff);
    }
    try std.testing.expect(!transition(openState(), .{ .continuation_recorded = .{ .turn = 5 } }).turn.?.facts.continues);
}

test "a stop that selects the open Turn marks it selected" {
    try std.testing.expect(transition(openState(), .{ .turn_selected = .{ .turn = 5 } }).turn.?.facts.selected);
}

const disagreeing: Claim.Change = .{ .stated = .{ .inputs_taken = .{ .through = 1, .next = 2 } } };

test "a claim folds what its writes state into the state it read, takes a derived state, and knows no state it cannot fold" {
    const opened = openState();
    const stated: Claim.Change = .{ .stated = .turn_closed };
    const derived: Claim.Change = .{ .derived = opened };
    const Case = struct { claim: Claim, changes: []const Claim.Change, write: Claim.Write };
    const cases = [_]Case{
        .{ .claim = .of(false, null), .changes = &.{}, .write = .keep },
        .{ .claim = .of(false, null), .changes = &.{stated}, .write = .unknown },
        .{ .claim = .of(true, null), .changes = &.{}, .write = .unknown },
        .{ .claim = .of(true, null), .changes = &.{ stated, disagreeing }, .write = .unknown },
        .{ .claim = .of(true, opened), .changes = &.{}, .write = .keep },
        .{ .claim = .of(true, opened), .changes = &.{stated}, .write = .{ .set = .idle } },
        .{ .claim = .of(true, opened), .changes = &.{ stated, .{ .stated = .{ .turn_selected = .{ .turn = 7 } } } }, .write = .{ .set = .idle } },
        .{ .claim = .of(true, .idle), .changes = &.{.{ .stated = .turn_closed }}, .write = .keep },
        .{ .claim = .of(true, opened), .changes = &.{disagreeing}, .write = .unknown },
        .{ .claim = .of(false, null), .changes = &.{ disagreeing, stated }, .write = .unknown },
        .{ .claim = .of(true, opened), .changes = &.{ disagreeing, derived }, .write = .{ .set = opened } },
        .{ .claim = .of(true, null), .changes = &.{ derived, stated }, .write = .{ .set = .idle } },
        .{ .claim = .of(true, opened), .changes = &.{derived}, .write = .keep },
        .{ .claim = .of(true, opened), .changes = &.{.{ .derived = .idle }}, .write = .{ .set = .idle } },
        .{ .claim = .of(true, null), .changes = &.{derived}, .write = .{ .set = opened } },
    };
    for (cases) |case| {
        var claim = case.claim;
        for (case.changes) |change| claim = claim.after(change);
        try std.testing.expectEqual(case.write, claim.write());
    }
}

test "a claim knows whether its Session has unattempted Actions only once it holds a state" {
    const waiting: State = .{ .open_actions = 2, .unattempted = 2 };
    const answered: Claim.Change = .{ .stated = .{ .call_answered = .{ .operation = 1, .background = true, .attempted = false, .count = 2 } } };
    const attempted: Claim.Change = .{ .stated = .action_attempted };
    const Case = struct { claim: Claim, changes: []const Claim.Change, waiting: ?bool };
    const cases = [_]Case{
        .{ .claim = .of(false, null), .changes = &.{}, .waiting = null },
        .{ .claim = .of(true, null), .changes = &.{}, .waiting = null },
        .{ .claim = .of(true, waiting), .changes = &.{disagreeing}, .waiting = null },
        .{ .claim = .of(true, waiting), .changes = &.{}, .waiting = true },
        .{ .claim = .of(true, waiting), .changes = &.{answered}, .waiting = false },
        .{ .claim = .of(true, waiting), .changes = &.{ attempted, attempted }, .waiting = false },
        .{ .claim = .of(true, .{ .open_actions = 2 }), .changes = &.{}, .waiting = false },
        .{ .claim = .of(true, null), .changes = &.{.{ .derived = waiting }}, .waiting = true },
        .{ .claim = .of(true, waiting), .changes = &.{.{ .derived = .idle }}, .waiting = false },
    };
    for (cases) |case| {
        var claim = case.claim;
        for (case.changes) |change| claim = claim.after(change);
        try std.testing.expectEqual(case.waiting, claim.waitingActions());
    }
}

test "a claim knows whether input waits only once it holds a state" {
    const waiting: State = .{ .queue = .{ .first = 5, .last = 8 } };
    const Case = struct { claim: Claim, changes: []const Claim.Change, waiting: ?bool };
    const cases = [_]Case{
        .{ .claim = .of(false, null), .changes = &.{}, .waiting = null },
        .{ .claim = .of(true, null), .changes = &.{}, .waiting = null },
        .{ .claim = .of(true, .idle), .changes = &.{}, .waiting = false },
        .{ .claim = .of(true, waiting), .changes = &.{}, .waiting = true },
        .{ .claim = .of(true, waiting), .changes = &.{.{ .stated = .{ .inputs_taken = .{ .through = 8, .next = null } } }}, .waiting = false },
        .{ .claim = .of(true, .idle), .changes = &.{.{ .stated = .{ .input_admitted = .{ .admission = 9, .at = 109 } } }}, .waiting = true },
        .{ .claim = .of(true, waiting), .changes = &.{.{ .stated = .{ .inputs_taken = .{ .through = 6, .next = null } } }}, .waiting = null },
        .{ .claim = .of(true, null), .changes = &.{.{ .derived = waiting }}, .waiting = true },
    };
    for (cases) |case| {
        var claim = case.claim;
        for (case.changes) |change| claim = claim.after(change);
        try std.testing.expectEqual(case.waiting, claim.inputWaiting());
    }
}

test "input waits from its admission until a Turn binds it or a stop excludes it, and a take names the input it leaves waiting" {
    const Step = struct { event: Event, queue: ?Queue, knows: bool = true };
    const steps = [_]Step{
        .{ .event = .{ .inputs_taken = .{ .through = 4, .next = null } }, .queue = null },
        .{ .event = .{ .input_admitted = .{ .admission = 5, .at = 105 } }, .queue = .{ .first = 5, .last = 5 } },
        .{ .event = .{ .input_admitted = .{ .admission = 8, .at = 108 } }, .queue = .{ .first = 5, .last = 8 } },
        .{ .event = .{ .inputs_taken = .{ .through = 4, .next = 5 } }, .queue = .{ .first = 5, .last = 8 } },
        .{ .event = .{ .inputs_taken = .{ .through = 5, .next = 8 } }, .queue = .{ .first = 8, .last = 8 } },
        .{ .event = .{ .input_admitted = .{ .admission = 9, .at = 109 } }, .queue = .{ .first = 8, .last = 9 } },
        .{ .event = .{ .inputs_taken = .{ .through = 8, .next = null } }, .queue = .{ .first = 8, .last = 9 }, .knows = false },
        .{ .event = .{ .inputs_taken = .{ .through = 8, .next = 10 } }, .queue = .{ .first = 8, .last = 9 }, .knows = false },
        .{ .event = .{ .inputs_taken = .{ .through = 8, .next = 8 } }, .queue = .{ .first = 8, .last = 9 }, .knows = false },
        .{ .event = .{ .inputs_taken = .{ .through = 9, .next = null } }, .queue = null },
        .{ .event = .{ .inputs_taken = .{ .through = 9, .next = 11 } }, .queue = null, .knows = false },
        .{ .event = .{ .input_admitted = .{ .admission = 12, .at = 112 } }, .queue = .{ .first = 12, .last = 12 } },
        .{ .event = .turn_closed, .queue = .{ .first = 12, .last = 12 } },
        .{ .event = .{ .inputs_taken = .{ .through = 30, .next = null } }, .queue = null },
    };
    var state: State = .idle;
    for (steps) |step| {
        try std.testing.expectEqual(step.knows, knows(state, step.event));
        if (step.knows) state = transition(state, step.event);
        try std.testing.expectEqual(bounds(step.queue), bounds(state.queue));
    }
    try std.testing.expectEqual(State.idle, state);
}

fn bounds(queue: ?Queue) ?[2]u64 {
    return if (queue) |held| .{ held.first, held.last } else null;
}

test "a claim forgets the state only when a take disagrees with the input it knows" {
    const waiting: State = .{ .queue = .{ .first = 5, .last = 8 } };
    const partial: Claim.Change = .{ .stated = .{ .inputs_taken = .{ .through = 6, .next = 8 } } };
    const whole: Claim.Change = .{ .stated = .{ .inputs_taken = .{ .through = 8, .next = null } } };
    const unnamed: Claim.Change = .{ .stated = .{ .inputs_taken = .{ .through = 6, .next = null } } };
    try std.testing.expectEqual(Claim.Write{ .set = .{ .queue = .{ .first = 8, .last = 8 } } }, Claim.of(true, waiting).after(partial).write());
    try std.testing.expectEqual(Claim.Write{ .set = .{ .queue = .{ .first = 8, .last = 8 } } }, Claim.of(true, null).after(.{ .derived = waiting }).after(partial).write());
    try std.testing.expectEqual(Claim.Write{ .set = .idle }, Claim.of(true, waiting).after(whole).write());
    try std.testing.expectEqual(Claim.Write.unknown, Claim.of(true, waiting).after(unnamed).write());
}

test "a claim knows whether its Session's open Turn continues only once it holds a state" {
    const answered = transition(openState(), .{ .resolved = .{ .operation = 40, .code = .answer } });
    const recorded: Claim.Change = .{ .stated = .{ .continuation_recorded = .{ .turn = 5 } } };
    const Case = struct { claim: Claim, changes: []const Claim.Change, turn: u64, continues: ?bool };
    const cases = [_]Case{
        .{ .claim = .of(false, null), .changes = &.{}, .turn = 5, .continues = null },
        .{ .claim = .of(false, null), .changes = &.{recorded}, .turn = 5, .continues = null },
        .{ .claim = .of(true, null), .changes = &.{}, .turn = 5, .continues = null },
        .{ .claim = .of(true, answered), .changes = &.{disagreeing}, .turn = 5, .continues = null },
        .{ .claim = .of(true, .idle), .changes = &.{}, .turn = 5, .continues = false },
        .{ .claim = .of(true, answered), .changes = &.{}, .turn = 5, .continues = false },
        .{ .claim = .of(true, answered), .changes = &.{recorded}, .turn = 5, .continues = true },
        .{ .claim = .of(true, answered), .changes = &.{recorded}, .turn = 6, .continues = false },
        .{ .claim = .of(true, openState()), .changes = &.{recorded}, .turn = 5, .continues = false },
        .{ .claim = .of(true, null), .changes = &.{ .{ .derived = answered }, recorded }, .turn = 5, .continues = true },
    };
    for (cases) |case| {
        var claim = case.claim;
        for (case.changes) |change| claim = claim.after(change);
        try std.testing.expectEqual(case.continues, claim.continues(case.turn));
    }
}

test "a claim knows a model call's tool group closed once its state holds every proposed call answered" {
    const proposing = transition(transition(openState(), .{ .call_proposed = .{ .operation = 40 } }), .{ .call_recorded = .{ .operation = 40, .rejected = false } });
    const bound = transition(proposing, .{ .call_bound = .{ .operation = 40 } });
    const resolved = transition(bound, .{ .resolved = .{ .operation = 40, .code = .tool_proposals } });
    const answered: Claim.Change = .{ .stated = .{ .call_answered = .{ .operation = 40, .background = false, .attempted = true } } };
    const backgrounded: Claim.Change = .{ .stated = .{ .call_backgrounded = .{ .operation = 40 } } };
    const answered_unresolved = transition(bound, answered.stated);
    const Case = struct { claim: Claim, changes: []const Claim.Change, operation: u64, group: ?Group };
    const cases = [_]Case{
        .{ .claim = .of(false, null), .changes = &.{answered}, .operation = 40, .group = null },
        .{ .claim = .of(true, null), .changes = &.{answered}, .operation = 40, .group = null },
        .{ .claim = .of(true, resolved), .changes = &.{disagreeing}, .operation = 40, .group = null },
        .{ .claim = .of(true, .idle), .changes = &.{}, .operation = 40, .group = null },
        .{ .claim = .of(true, resolved), .changes = &.{answered}, .operation = 41, .group = null },
        .{ .claim = .of(true, transition(State.idle, .{ .turn_opened = .{ .turn = 5, .first_admission = 3, .input_cutoff = 4, .operation = 40, .retry_start = false } })), .changes = &.{}, .operation = 40, .group = null },
        .{ .claim = .of(true, resolved), .changes = &.{}, .operation = 40, .group = .open },
        .{ .claim = .of(true, answered_unresolved), .changes = &.{}, .operation = 40, .group = .open },
        .{ .claim = .of(true, transition(answered_unresolved, .{ .resolved = .{ .operation = 40, .code = .answer } })), .changes = &.{}, .operation = 40, .group = .open },
        .{ .claim = .of(true, resolved), .changes = &.{answered}, .operation = 40, .group = .{ .closed = 5 } },
        .{ .claim = .of(true, resolved), .changes = &.{backgrounded}, .operation = 40, .group = .{ .closed = 5 } },
        .{ .claim = .of(true, null), .changes = &.{ .{ .derived = resolved }, answered }, .operation = 40, .group = .{ .closed = 5 } },
        .{ .claim = .of(true, transition(answered_unresolved, .{ .resolved = .{ .operation = 40, .code = .tool_proposals } })), .changes = &.{}, .operation = 40, .group = .{ .closed = 5 } },
    };
    for (cases) |case| {
        var claim = case.claim;
        for (case.changes) |change| claim = claim.after(change);
        try std.testing.expectEqual(case.group, claim.group(case.operation));
    }
}

test "a Session's open Turn, model call, Action count, continuation and first waiting input come from its state" {
    const unresolved: readiness_rule.Current = .{ .own = true, .resolution = .unresolved, .retry_due_at_ms = 0, .attempt_ordinal = 1, .proposals = 0, .calls = 0, .unanswered = 0, .unbound = 0 };
    var resolved = unresolved;
    resolved.resolution = .{ .resolved = .answer };
    const turn = struct {
        fn of(current: ?readiness_rule.Current) Turn {
            return .{ .id = 7, .first_admission = 3, .input_cutoff = 4, .facts = .{ .operation = 11, .continues = false, .selected = false, .retry_start = false, .responded = false, .current = current } };
        }
    }.of;
    var continuing = turn(resolved);
    continuing.facts.continues = true;
    const cases = [_]struct { state: State, open: Open }{
        .{ .state = .idle, .open = .none },
        .{ .state = .{ .open_actions = 2 }, .open = .{ .turn_id = null, .call_id = null } },
        .{ .state = .{ .turn = turn(null) }, .open = .{ .turn_id = 7, .call_id = null } },
        .{ .state = .{ .turn = turn(unresolved), .open_actions = 1 }, .open = .{ .turn_id = 7, .call_id = 11 } },
        .{ .state = .{ .turn = turn(resolved), .queue = .{ .first = 5, .last = 6 } }, .open = .{ .turn_id = 7, .call_id = null, .queue_first = 5 } },
        .{ .state = .{ .queue = .{ .first = 8, .last = 9, .skills = 2 } }, .open = .{ .turn_id = null, .call_id = null, .queue_first = 8 } },
        .{ .state = .{ .turn = continuing }, .open = .{ .turn_id = 7, .call_id = null, .continues = true } },
    };
    for (cases) |case| try std.testing.expectEqual(case.open, openOf(case.state));
}

test "every event moves a Session's state as its row in this table says" {
    const open = openState();
    const opened_turn: Turn = .{ .id = 5, .first_admission = 3, .input_cutoff = 4, .facts = .{ .operation = 40, .continues = false, .selected = false, .retry_start = true, .responded = false, .current = null } };
    const Case = struct { before: State, event: Event, after: State };
    const after = struct {
        fn turn(change: fn (*Turn) void) State {
            var state = openState();
            change(&state.turn.?);
            return state;
        }
        fn current(change: fn (*readiness_rule.Current) void) State {
            var state = openState();
            change(&state.turn.?.facts.current.?);
            return state;
        }
        fn continued(turn_state: *Turn) void {
            turn_state.input_cutoff = 9;
            turn_state.facts.operation = 41;
            turn_state.facts.current = null;
        }
        fn selected(turn_state: *Turn) void {
            turn_state.facts.selected = true;
        }
        fn attempted(current_call: *readiness_rule.Current) void {
            current_call.attempt_ordinal = 2;
        }
        fn retrying(current_call: *readiness_rule.Current) void {
            current_call.retry_due_at_ms = 900;
        }
        fn resolved(current_call: *readiness_rule.Current) void {
            current_call.resolution = .{ .resolved = .interrupted };
            current_call.retry_due_at_ms = null;
        }
        fn proposed(current_call: *readiness_rule.Current) void {
            current_call.proposals = 1;
            current_call.unanswered = 1;
            current_call.unbound = 1;
        }
        fn recorded(current_call: *readiness_rule.Current) void {
            current_call.calls = 1;
        }
        fn bound() State {
            var state = openState();
            state.open_actions = 1;
            state.unattempted = 1;
            return state;
        }
    };
    const cases = [_]Case{
        .{ .before = .idle, .event = .{ .turn_opened = .{ .turn = 5, .first_admission = 3, .input_cutoff = 4, .operation = 40, .retry_start = true } }, .after = .{ .turn = opened_turn } },
        .{ .before = open, .event = .{ .turn_continued = .{ .input_cutoff = 9, .operation = 41 } }, .after = after.turn(after.continued) },
        .{ .before = open, .event = .turn_closed, .after = .idle },
        .{ .before = .{ .turn = opened_turn }, .event = .{ .operation_opened = .{ .turn = 5, .operation = 40, .response = true } }, .after = blk: {
            var state = open;
            state.turn.?.facts.retry_start = true;
            break :blk state;
        } },
        .{ .before = open, .event = .{ .attempt_started = .{ .operation = 40, .attempt_ordinal = 2 } }, .after = after.current(after.attempted) },
        .{ .before = open, .event = .{ .retry_scheduled = .{ .operation = 40, .due_at_ms = 900 } }, .after = after.current(after.retrying) },
        .{ .before = open, .event = .{ .resolved = .{ .operation = 40, .code = .interrupted } }, .after = after.current(after.resolved) },
        .{ .before = open, .event = .{ .call_proposed = .{ .operation = 40 } }, .after = after.current(after.proposed) },
        .{ .before = open, .event = .{ .call_recorded = .{ .operation = 40, .rejected = false } }, .after = after.current(after.recorded) },
        .{ .before = open, .event = .{ .call_bound = .{ .operation = 40 } }, .after = after.bound() },
        .{ .before = after.bound(), .event = .{ .call_answered = .{ .operation = 40, .background = true, .attempted = false } }, .after = open },
        .{ .before = after.bound(), .event = .action_attempted, .after = blk: {
            var state = after.bound();
            state.unattempted = 0;
            break :blk state;
        } },
        .{ .before = open, .event = .action_offered_again, .after = blk: {
            var state = open;
            state.unattempted = 1;
            break :blk state;
        } },
        .{ .before = open, .event = .{ .call_backgrounded = .{ .operation = 40 } }, .after = open },
        .{ .before = open, .event = .{ .continuation_recorded = .{ .turn = 5 } }, .after = open },
        .{ .before = open, .event = .{ .turn_selected = .{ .turn = 5 } }, .after = after.turn(after.selected) },
        .{ .before = .idle, .event = .{ .input_admitted = .{ .admission = 6, .at = 106 } }, .after = .{ .queue = .{ .first = 6, .last = 6, .at = .{ .first = 106, .earliest = 106 } } } },
        .{ .before = .idle, .event = .{ .instructions_added = 7 }, .after = .{ .pending = .{ .instructions = 1, .instructions_bytes = 7 } } },
        .{ .before = .idle, .event = .{ .agents_md_added = 8 }, .after = .{ .pending = .{ .agents_md = 1, .agents_md_bytes = 8 } } },
        .{ .before = .{ .pending = .{ .instructions = 1, .agents_md = 2 } }, .event = .context_projected, .after = .idle },
        .{ .before = .idle, .event = .{ .compacted = .{ .unchanged = true } }, .after = .{ .at_base = true } },
        .{ .before = .{ .at_base = true }, .event = .context_advanced, .after = .idle },
        .{ .before = .idle, .event = .child_started, .after = .in_tree },
        .{ .before = .{ .queue = .{ .first = 6, .last = 6 } }, .event = .{ .inputs_taken = .{ .through = 6, .next = null } }, .after = .idle },
        .{ .before = .{ .queue = .{ .first = 6, .last = 9 } }, .event = .{ .inputs_taken = .{ .through = 6, .next = 9 } }, .after = .{ .queue = .{ .first = 9, .last = 9 } } },
    };
    var seen: std.EnumSet(std.meta.Tag(Event)) = .empty;
    for (cases) |case| {
        seen.insert(case.event);
        try std.testing.expectEqual(case.after, transition(case.before, case.event));
    }
    try std.testing.expect(seen.eql(.full));
}

test "every state survives its detail, and text of another version or shape is not a state" {
    var states = [_]State{ .idle, openState(), transition(openState(), .{ .resolved = .{ .operation = 40, .code = .tool_proposals } }), transition(openState(), .{ .resolved = .{ .operation = 40, .code = null } }), .{ .open_actions = 3 }, openState(), .{ .queue = .{ .first = 7, .last = 7 } }, openState() };
    states[1].turn.?.facts.continues = true;
    states[1].turn.?.facts.selected = true;
    states[2].turn.?.facts.current = null;
    states[5].open_actions = std.math.maxInt(u48);
    states[5].turn.?.facts.current.?.retry_due_at_ms = null;
    states[7].open_actions = 2;
    states[7].unattempted = 1;
    states[7].queue = .{ .first = 9, .last = std.math.maxInt(i64), .at = .{ .first = 4, .earliest = 2 } };
    states[7].turn.?.admitted = 3;
    states[6].tree = true;
    states[7].turn.?.facts.current.?.retry_due_at_ms = 1_800_000_000_000;
    for (states) |state| {
        const text = detail.encode(state);
        try std.testing.expectEqual(@as(?State, state), detail.decode(text.slice()));
    }
    try std.testing.expectEqualStrings(detail.idle_text, detail.encode(.idle).slice());
    const id = std.math.maxInt(i64);
    const count = std.math.maxInt(u48);
    const widest: State = .{ .at_base = true, .pending = .{ .instructions = count, .instructions_bytes = count, .agents_md = count, .agents_md_bytes = count }, .tree = true, .open_actions = count, .unattempted = count, .queue = .{ .first = id, .last = id, .skills = count, .weight = .{ .bytes = count, .parts = count, .skill_bytes = count }, .at = .{ .first = id, .earliest = id } }, .turn = .{ .id = id, .first_admission = id, .input_cutoff = id, .admitted = id, .facts = .{
        .operation = id,
        .continues = false,
        .selected = false,
        .retry_start = false,
        .responded = false,
        .current = .{ .own = true, .resolution = .{ .resolved = .context_overflow }, .retry_due_at_ms = id, .attempt_ordinal = count, .proposals = count, .calls = count, .unanswered = count, .unbound = count },
    } } };
    try std.testing.expectEqual(@as(?State, widest), detail.decode(detail.encode(widest).slice()));
    const refused = [_][]const u8{
        "",
        "{}",
        "{\"v\":1}",
        "{\"v\":2}",
        "{\"v\":3,\"queue\":[1,2,0,null,0,0,null,null]}",
        "{\"v\":3,\"queue\":[1,2,0,0,0,0,1,null]}",
        "{\"v\":3,\"queue\":[0,3,0,0,0,0,null,null]}",
        "{\"v\":3,\"queue\":[4,3,0,0,0,0,null,null]}",
        "{\"v\":3,\"queue\":[1,9223372036854775808,0,0,0,0,null,null]}",
        "{\"v\":3,\"open\":[0,3,4,40,false,false,false,false,null,null]}",
        "{\"v\":3,\"open\":[5,0,4,40,false,false,false,false,null,null]}",
        "{\"v\":3,\"open\":[5,4,3,40,false,false,false,false,null,null]}",
        "{\"v\":3,\"open\":[5,3,9223372036854775808,40,false,false,false,false,null,null]}",
        "{\"v\":3,\"open\":[5,3,4,0,false,false,false,false,null,null]}",
        "{\"v\":3,\"queue\":{\"first\":1,\"last\":2}}",
        "{\"v\":3,\"extra\":1}",
        "{\"v\":3,\"open_actions\":-1}",
        "{\"v\":3,\"open_actions\":281474976710656}",
        "{\"v\":3,\"pending\":[1,281474976710656,0,0]}",
        "{\"v\":3,\"turn\":{\"id\":5}}",
        "{\"v\":3,\"turn\":{\"id\":5,\"first_admission\":3,\"input_cutoff\":4,\"operation\":40,\"continues\":false,\"selected\":false,\"retry_start\":false,\"responded\":false,\"current\":{\"resolution\":\"shrug\",\"attempt\":1,\"proposals\":0,\"calls\":0,\"unanswered\":0,\"unbound\":0}}}",
    };
    for (refused) |text| try std.testing.expectEqual(@as(?State, null), detail.decode(text));
}

test "a lone Session owes from its open Turn's first input or its earliest queued input, whatever their admission order" {
    var state = transition(State.idle, .{ .input_admitted = .{ .admission = 5, .at = 200 } });
    state = transition(state, .{ .input_admitted = .{ .admission = 6, .at = 100 } });
    try std.testing.expectEqual(Admitted{ .first = 200, .earliest = 100 }, state.queue.?.at.?);
    try std.testing.expectEqual(Owed{ .since = 100 }, owed(state).?);
    state = transition(state, .{ .input_admitted = .{ .admission = 4, .at = 300 } });
    try std.testing.expectEqual(Admitted{ .first = 300, .earliest = 100 }, state.queue.?.at.?);
    state = transition(state, .{ .turn_opened = .{ .turn = 9, .first_admission = 4, .input_cutoff = 6, .operation = 40, .retry_start = false } });
    try std.testing.expectEqual(@as(?u64, 300), state.turn.?.admitted);
    state = transition(state, .{ .inputs_taken = .{ .through = 6, .next = null } });
    try std.testing.expectEqual(Owed{ .since = 300 }, owed(state).?);
    try std.testing.expectEqual(Owed{ .since = null }, owed(transition(state, .turn_closed)).?);
    try std.testing.expectEqual(Owed{ .since = null }, owed(.idle).?);
}

test "a Session in a tree or holding input whose admitted_at it lost owes nothing it can name" {
    var queued = transition(State.idle, .{ .input_admitted = .{ .admission = 5, .at = 200 } });
    queued = transition(queued, .{ .input_admitted = .{ .admission = 6, .at = 100 } });
    const partial = transition(queued, .{ .inputs_taken = .{ .through = 5, .next = 6 } });
    try std.testing.expectEqual(@as(?Owed, null), owed(partial));
    try std.testing.expectEqual(@as(?Owed, null), owed(transition(partial, .{ .input_admitted = .{ .admission = 7, .at = 50 } })));
    const unnamed_turn = transition(partial, .{ .turn_opened = .{ .turn = 9, .first_admission = 6, .input_cutoff = 6, .operation = 40, .retry_start = false } });
    try std.testing.expectEqual(@as(?u64, null), unnamed_turn.turn.?.admitted);
    try std.testing.expectEqual(@as(?Owed, null), owed(transition(unnamed_turn, .{ .inputs_taken = .{ .through = 6, .next = null } })));
    try std.testing.expectEqual(@as(?Owed, null), owed(transition(queued, .child_started)));
    try std.testing.expectEqual(@as(?Owed, null), owed(.in_tree));
}

test "a stored state agrees with a derived one except where it lost an admitted_at" {
    var queued = transition(State.idle, .{ .input_admitted = .{ .admission = 5, .at = 200 } });
    queued = transition(queued, .{ .input_admitted = .{ .admission = 6, .at = 100 } });
    try std.testing.expect(agrees(queued, queued));
    const lost = transition(queued, .{ .inputs_taken = .{ .through = 5, .next = 6 } });
    var derived = lost;
    derived.queue.?.at = .{ .first = 100, .earliest = 100 };
    try std.testing.expect(agrees(lost, derived));
    try std.testing.expect(!agrees(derived, lost));
    var other = queued;
    other.queue.?.at.?.earliest = 99;
    try std.testing.expect(!agrees(queued, other));
    try std.testing.expect(!agrees(.idle, .in_tree));
    try std.testing.expect(agrees(.in_tree, .idle));
}

test "the waiting queue's skill total grows with each admitted input, keeps what a partial take leaves and empties with the queue" {
    var state = transition(State.idle, .{ .input_admitted = .{ .admission = 5, .at = 105 } });
    state = transition(state, .{ .input_admitted = .{ .admission = 6, .at = 106, .skills = 2 } });
    state = transition(state, .{ .input_admitted = .{ .admission = 7, .at = 107, .skills = 1 } });
    try std.testing.expectEqual(@as(u64, 3), state.queue.?.skills);
    const partial = transition(state, .{ .inputs_taken = .{ .through = 6, .next = 7, .skills = 2 } });
    try std.testing.expectEqual(@as(u64, 1), partial.queue.?.skills);
    try std.testing.expectEqual(@as(?Queue, null), transition(partial, .{ .inputs_taken = .{ .through = 7, .next = null, .skills = 1 } }).queue);
    try std.testing.expectEqual(@as(u64, 3), detail.decode(detail.encode(state).slice()).?.queue.?.skills);
}

test "waiting weights survive detail and partial consumption until the queue clears" {
    const first: Weight = .{ .bytes = 13, .parts = 1, .skill_bytes = 11 };
    const last: Weight = .{ .bytes = 7, .skill_bytes = 19 };
    var state = transition(.idle, .{ .input_admitted = .{ .admission = 3, .at = 10, .weight = first } });
    state = transition(state, .{ .input_admitted = .{ .admission = 4, .at = 11, .weight = last } });
    state = detail.decode(detail.encode(state).slice()).?;
    try std.testing.expectEqual(Weight{ .bytes = 20, .parts = 1, .skill_bytes = 30 }, state.queue.?.weight);
    state = transition(state, .{ .inputs_taken = .{ .through = 3, .next = 4, .weight = first } });
    try std.testing.expectEqual(last, detail.decode(detail.encode(state).slice()).?.queue.?.weight);
    try std.testing.expect(transition(state, .{ .inputs_taken = .{ .through = 4, .next = null } }).queue == null);
}

test "pending context accumulates until projection and survives Turn changes" {
    var state = transition(openState(), .{ .instructions_added = 9 });
    state = transition(state, .{ .agents_md_added = 0 });
    state = transition(state, .{ .instructions_added = 4 });
    state = transition(state, .{ .agents_md_added = 11 });
    state = detail.decode(detail.encode(state).slice()).?;
    try std.testing.expectEqual(openState(), transition(state, .context_projected));
    state = transition(state, .turn_closed);
    try std.testing.expectEqual(Pending{ .instructions = 2, .instructions_bytes = 13, .agents_md = 2, .agents_md_bytes = 11 }, state.pending);
    try std.testing.expectEqualStrings(detail.idle_text, detail.encode(transition(state, .context_projected)).slice());
}

test "legacy Turn objects decode without pending context and ambiguous Turns are refused" {
    const legacy =
        \\{"v":3,"turn":{"id":5,"first_admission":3,"input_cutoff":4,"operation":40,"continues":false,"selected":false,"retry_start":false,"responded":true,"current":{"resolution":"unresolved","retry_due_at_ms":0,"attempt":1,"proposals":0,"calls":0,"unanswered":0,"unbound":0}}
    ;
    try std.testing.expectEqual(openState(), detail.decode(legacy ++ "}").?);
    try std.testing.expect(detail.decode(legacy ++ ",\"open\":[5,3,4,40,false,false,false,true,null,null]}") == null);
    try std.testing.expect(detail.decode("{\"v\":3,\"pending\":[1,2,3]}") == null);
    try std.testing.expect(detail.decode(detail.idle_text ++ @as([detail.max_bytes]u8, @splat(32))) == null);
}

test "stored context counts and the queued skill weight keep their version 3 positions" {
    const bytes =
        \\{"v":3,"queue":[3,7,2,19,4,27,null,null],"pending":[5,31,6,43]}
    ;
    const state = detail.decode(bytes) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Queue{ .first = 3, .last = 7, .skills = 2, .weight = .{ .bytes = 19, .parts = 4, .skill_bytes = 27 } }, state.queue.?);
    try std.testing.expectEqual(Pending{ .instructions = 5, .instructions_bytes = 31, .agents_md = 6, .agents_md_bytes = 43 }, state.pending);
    try std.testing.expectEqualStrings(bytes, detail.encode(state).slice());
}
