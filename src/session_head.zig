const std = @import("std");
const readiness_rule = @import("readiness_rule.zig");
const turn_policy = @import("turn_policy.zig");

pub const Head = struct {
    turn: ?Turn = null,

    pub const idle: Head = .{};
};

pub const Turn = struct {
    id: u64,
    first_admission: u64,
    input_cutoff: u64,
    facts: readiness_rule.Turn,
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
    call_answered: struct { operation: u64, background: bool, count: u64 = 1 },
    continuation_recorded: struct { turn: u64 },
    turn_selected: struct { turn: u64 },
};

pub fn proposed(operation: u64, call: bool) ?Event {
    return if (call) .{ .call_proposed = .{ .operation = operation } } else null;
}

pub fn transition(head: Head, event: Event) Head {
    var next = head;
    switch (event) {
        .turn_opened => |opened| next.turn = .{
            .id = opened.turn,
            .first_admission = opened.first_admission,
            .input_cutoff = opened.input_cutoff,
            .facts = .{ .operation = opened.operation, .continues = false, .selected = false, .retry_start = opened.retry_start, .responded = false, .current = null },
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
        .call_bound => |bound| if (currentOf(&next, bound.operation)) |current| {
            current.unbound -|= 1;
        },
        .call_answered => |call| if (!call.background) if (currentOf(&next, call.operation)) |current| {
            current.unanswered -|= call.count;
        },
        .continuation_recorded => |recorded| if (next.turn) |*turn| if (turn.id == recorded.turn) {
            if (turn.facts.current) |current| {
                if (readiness_rule.continuesWithoutInput(current)) turn.facts.continues = true;
            }
        },
        .turn_selected => |selected| if (next.turn) |*turn| if (turn.id == selected.turn) {
            turn.facts.selected = true;
        },
    }
    return next;
}

fn currentOf(head: *Head, operation: u64) ?*readiness_rule.Current {
    const turn = if (head.turn) |*turn| turn else return null;
    if (turn.facts.operation != operation) return null;
    return if (turn.facts.current) |*current| current else null;
}

pub const Claim = union(enum) {
    unread,
    unread_moved,
    underived,
    folded: Folded,
    forgotten,
    derived: Head,
    checking: Head,

    pub const Folded = struct { stored: Head, state: Head };

    pub const Change = union(enum) { stated: Event, forget, check, derived: Head };

    pub const Write = union(enum) { keep, set: Head, derive };

    pub fn of(read: bool, stored: ?Head) Claim {
        if (!read) return .unread;
        const head = stored orelse return .underived;
        return .{ .folded = .{ .stored = head, .state = head } };
    }

    pub fn after(claim: Claim, change: Change) Claim {
        return switch (change) {
            .derived => |head| switch (claim) {
                .checking => |stored| .{ .folded = .{ .stored = stored, .state = head } },
                else => .{ .derived = head },
            },
            .check => switch (claim) {
                .folded => |folded| .{ .checking = folded.stored },
                else => claim,
            },
            .forget => if (claim == .underived) .underived else .forgotten,
            .stated => |event| switch (claim) {
                .unread => .unread_moved,
                .folded => |folded| .{ .folded = .{ .stored = folded.stored, .state = transition(folded.state, event) } },
                .derived => |head| .{ .derived = transition(head, event) },
                .unread_moved, .underived, .forgotten, .checking => claim,
            },
        };
    }

    pub fn unfolded(claims: []const Claim, places: []usize) usize {
        var count: usize = 0;
        for (claims, 0..) |claim, at| if (claim.write() == .derive) {
            places[count] = at;
            count += 1;
        };
        return count;
    }

    pub fn write(claim: Claim) Write {
        return switch (claim) {
            .unread => .keep,
            .unread_moved, .underived, .forgotten, .checking => .derive,
            .folded => |folded| if (std.meta.eql(folded.state, folded.stored)) .keep else .{ .set = folded.state },
            .derived => |head| .{ .set = head },
        };
    }
};

pub const encoding = struct {
    pub const version: u8 = 1;
    pub const max_bytes = 3 + 10 * 8;
    pub const idle_bytes = [2]u8{ version, 0 };

    const Flag = enum(u3) { open, continues, selected, retry_start, responded, current, retry_due };

    pub const Bytes = struct {
        buffer: [max_bytes]u8 = undefined,
        len: usize = 0,

        pub fn slice(bytes: *const Bytes) []const u8 {
            return bytes.buffer[0..bytes.len];
        }
    };

    pub fn encode(head: Head) Bytes {
        var out: Bytes = .{};
        out.buffer[0] = version;
        const turn = head.turn orelse {
            out.buffer[1] = 0;
            out.len = 2;
            return out;
        };
        const facts = turn.facts;
        var flags: u8 = bit(.open);
        if (facts.continues) flags |= bit(.continues);
        if (facts.selected) flags |= bit(.selected);
        if (facts.retry_start) flags |= bit(.retry_start);
        if (facts.responded) flags |= bit(.responded);
        const current = facts.current orelse readiness_rule.Current{ .own = true, .resolution = .unresolved, .retry_due_at_ms = null, .attempt_ordinal = 0, .proposals = 0, .calls = 0, .unanswered = 0, .unbound = 0 };
        if (facts.current != null) flags |= bit(.current);
        if (current.retry_due_at_ms != null) flags |= bit(.retry_due);
        out.buffer[1] = flags;
        out.buffer[2] = resolutionByte(current.resolution);
        const numbers = [_]u64{ turn.id, turn.first_admission, turn.input_cutoff, facts.operation, current.retry_due_at_ms orelse 0, current.attempt_ordinal, current.proposals, current.calls, current.unanswered, current.unbound };
        for (numbers, 0..) |number, index| std.mem.writeInt(u64, out.buffer[3 + index * 8 ..][0..8], number, .little);
        out.len = max_bytes;
        return out;
    }

    pub fn decode(bytes: []const u8) ?Head {
        if (bytes.len < 2 or bytes[0] != version) return null;
        const flags = bytes[1];
        if (flags & bit(.open) == 0) return if (bytes.len == 2 and flags == 0) Head.idle else null;
        if (bytes.len != max_bytes) return null;
        const resolution = resolutionOf(bytes[2]) orelse return null;
        var numbers: [10]u64 = undefined;
        for (&numbers, 0..) |*number, index| number.* = std.mem.readInt(u64, bytes[3 + index * 8 ..][0..8], .little);
        const has = struct {
            fn flag(all: u8, comptime which: Flag) bool {
                return all & bit(which) != 0;
            }
        }.flag;
        return .{ .turn = .{
            .id = numbers[0],
            .first_admission = numbers[1],
            .input_cutoff = numbers[2],
            .facts = .{
                .operation = numbers[3],
                .continues = has(flags, .continues),
                .selected = has(flags, .selected),
                .retry_start = has(flags, .retry_start),
                .responded = has(flags, .responded),
                .current = if (has(flags, .current)) .{
                    .own = true,
                    .resolution = resolution,
                    .retry_due_at_ms = if (has(flags, .retry_due)) numbers[4] else null,
                    .attempt_ordinal = numbers[5],
                    .proposals = numbers[6],
                    .calls = numbers[7],
                    .unanswered = numbers[8],
                    .unbound = numbers[9],
                } else null,
            },
        } };
    }

    fn bit(comptime flag: Flag) u8 {
        return @as(u8, 1) << @backingInt(flag);
    }

    fn resolutionByte(resolution: readiness_rule.Resolution) u8 {
        return switch (resolution) {
            .unresolved => 0,
            .resolved => |code| if (code) |known| 2 + @as(u8, @backingInt(known)) else 1,
        };
    }

    fn resolutionOf(byte: u8) ?readiness_rule.Resolution {
        return switch (byte) {
            0 => .unresolved,
            1 => .{ .resolved = null },
            else => if (byte - 2 < std.enums.values(turn_policy.Resolution).len) .{ .resolved = @fromBackingInt(@intCast(byte - 2)) } else null,
        };
    }
};

fn openHead() Head {
    return transition(
        transition(Head.idle, .{ .turn_opened = .{ .turn = 5, .first_admission = 3, .input_cutoff = 4, .operation = 40, .retry_start = false } }),
        .{ .operation_opened = .{ .turn = 5, .operation = 40, .response = true } },
    );
}

fn currentFacts(head: Head) readiness_rule.Current {
    return head.turn.?.facts.current.?;
}

test "a Turn opens on its Operation, which starts unresolved at its first attempt once its row is written" {
    const named = transition(Head.idle, .{ .turn_opened = .{ .turn = 5, .first_admission = 3, .input_cutoff = 4, .operation = 40, .retry_start = true } });
    try std.testing.expectEqual(@as(?readiness_rule.Current, null), named.turn.?.facts.current);
    try std.testing.expect(named.turn.?.facts.retry_start);
    const head = openHead();
    const current = currentFacts(head);
    try std.testing.expect(current.resolution == .unresolved);
    try std.testing.expectEqual(@as(?u64, 0), current.retry_due_at_ms);
    try std.testing.expectEqual(@as(u64, 1), current.attempt_ordinal);
    try std.testing.expect(head.turn.?.facts.responded);
    const compaction = transition(named, .{ .operation_opened = .{ .turn = 5, .operation = 40, .response = false } });
    try std.testing.expect(!compaction.turn.?.facts.responded);
    try std.testing.expectEqual(@as(?Turn, null), transition(head, .turn_closed).turn);
}

test "events for another Turn or another Operation leave the head as it was" {
    const head = openHead();
    const others = [_]Event{
        .{ .operation_opened = .{ .turn = 6, .operation = 40, .response = true } },
        .{ .attempt_started = .{ .operation = 41, .attempt_ordinal = 2 } },
        .{ .retry_scheduled = .{ .operation = 41, .due_at_ms = 9 } },
        .{ .resolved = .{ .operation = 41, .code = .answer } },
        .{ .call_proposed = .{ .operation = 41 } },
        .{ .call_recorded = .{ .operation = 41, .rejected = false } },
        .{ .call_bound = .{ .operation = 41 } },
        .{ .call_answered = .{ .operation = 41, .background = false } },
        .{ .continuation_recorded = .{ .turn = 6 } },
        .{ .turn_selected = .{ .turn = 6 } },
    };
    for (others) |event| try std.testing.expectEqual(head, transition(head, event));
    for (others) |event| try std.testing.expectEqual(Head.idle, transition(Head.idle, event));
}

test "attempts, retries and resolutions move the current Operation" {
    var head = transition(openHead(), .{ .retry_scheduled = .{ .operation = 40, .due_at_ms = 900 } });
    try std.testing.expectEqual(@as(?u64, 900), currentFacts(head).retry_due_at_ms);
    head = transition(head, .{ .attempt_started = .{ .operation = 40, .attempt_ordinal = 2 } });
    try std.testing.expectEqual(@as(?u64, 0), currentFacts(head).retry_due_at_ms);
    try std.testing.expectEqual(@as(u64, 2), currentFacts(head).attempt_ordinal);
    head = transition(head, .{ .resolved = .{ .operation = 40, .code = null } });
    try std.testing.expectEqual(@as(?u64, null), currentFacts(head).retry_due_at_ms);
    try std.testing.expectEqual(readiness_rule.Resolution{ .resolved = null }, currentFacts(head).resolution);
}

test "proposed calls count until each is rejected, or bound and answered in the foreground" {
    const Step = struct { event: Event, proposals: u64, calls: u64, unanswered: u64, unbound: u64 };
    const steps = [_]Step{
        .{ .event = .{ .call_proposed = .{ .operation = 40 } }, .proposals = 1, .calls = 0, .unanswered = 1, .unbound = 1 },
        .{ .event = .{ .call_proposed = .{ .operation = 40 } }, .proposals = 2, .calls = 0, .unanswered = 2, .unbound = 2 },
        .{ .event = .{ .call_recorded = .{ .operation = 40, .rejected = true } }, .proposals = 2, .calls = 1, .unanswered = 1, .unbound = 1 },
        .{ .event = .{ .call_recorded = .{ .operation = 40, .rejected = false } }, .proposals = 2, .calls = 2, .unanswered = 1, .unbound = 1 },
        .{ .event = .{ .call_bound = .{ .operation = 40 } }, .proposals = 2, .calls = 2, .unanswered = 1, .unbound = 0 },
        .{ .event = .{ .call_answered = .{ .operation = 40, .background = true } }, .proposals = 2, .calls = 2, .unanswered = 1, .unbound = 0 },
        .{ .event = .{ .call_answered = .{ .operation = 40, .background = false } }, .proposals = 2, .calls = 2, .unanswered = 0, .unbound = 0 },
        .{ .event = .{ .call_proposed = .{ .operation = 40 } }, .proposals = 3, .calls = 2, .unanswered = 1, .unbound = 1 },
        .{ .event = .{ .call_proposed = .{ .operation = 40 } }, .proposals = 4, .calls = 2, .unanswered = 2, .unbound = 2 },
        .{ .event = .{ .call_answered = .{ .operation = 40, .background = true, .count = 2 } }, .proposals = 4, .calls = 2, .unanswered = 2, .unbound = 2 },
        .{ .event = .{ .call_answered = .{ .operation = 40, .background = false, .count = 2 } }, .proposals = 4, .calls = 2, .unanswered = 0, .unbound = 2 },
    };
    var head = openHead();
    for (steps) |step| {
        head = transition(head, step.event);
        const current = currentFacts(head);
        try std.testing.expectEqual(step.proposals, current.proposals);
        try std.testing.expectEqual(step.calls, current.calls);
        try std.testing.expectEqual(step.unanswered, current.unanswered);
        try std.testing.expectEqual(step.unbound, current.unbound);
    }
}

test "a continuation is recorded only when the current Operation continues without input, and a new Operation clears it" {
    const Case = struct { code: ?turn_policy.Resolution, continues: bool };
    const cases = [_]Case{
        .{ .code = .answer, .continues = true },
        .{ .code = .compacted, .continues = true },
        .{ .code = .context_overflow, .continues = true },
        .{ .code = .interrupted, .continues = false },
        .{ .code = .tool_proposals, .continues = false },
        .{ .code = null, .continues = false },
    };
    for (cases) |case| {
        const resolved = transition(openHead(), .{ .resolved = .{ .operation = 40, .code = case.code } });
        const recorded = transition(resolved, .{ .continuation_recorded = .{ .turn = 5 } });
        try std.testing.expectEqual(case.continues, recorded.turn.?.facts.continues);
        const moved = transition(recorded, .{ .turn_continued = .{ .input_cutoff = 9, .operation = 41 } });
        try std.testing.expect(!moved.turn.?.facts.continues);
        try std.testing.expectEqual(@as(?readiness_rule.Current, null), moved.turn.?.facts.current);
        try std.testing.expectEqual(@as(u64, 9), moved.turn.?.input_cutoff);
    }
    try std.testing.expect(!transition(openHead(), .{ .continuation_recorded = .{ .turn = 5 } }).turn.?.facts.continues);
}

test "a stop that selects the open Turn marks it selected" {
    try std.testing.expect(transition(openHead(), .{ .turn_selected = .{ .turn = 5 } }).turn.?.facts.selected);
}

test "a claim folds what its writes state into the head it read, and derives a head it cannot fold" {
    const opened = openHead();
    const stated: Claim.Change = .{ .stated = .turn_closed };
    const derived: Claim.Change = .{ .derived = opened };
    const Case = struct { claim: Claim, changes: []const Claim.Change, write: Claim.Write };
    const cases = [_]Case{
        .{ .claim = .of(false, null), .changes = &.{}, .write = .keep },
        .{ .claim = .of(false, null), .changes = &.{stated}, .write = .derive },
        .{ .claim = .of(true, null), .changes = &.{}, .write = .derive },
        .{ .claim = .of(true, null), .changes = &.{ stated, .forget }, .write = .derive },
        .{ .claim = .of(true, opened), .changes = &.{}, .write = .keep },
        .{ .claim = .of(true, opened), .changes = &.{stated}, .write = .{ .set = .idle } },
        .{ .claim = .of(true, opened), .changes = &.{ stated, .{ .stated = .{ .turn_selected = .{ .turn = 7 } } } }, .write = .{ .set = .idle } },
        .{ .claim = .of(true, .idle), .changes = &.{.{ .stated = .turn_closed }}, .write = .keep },
        .{ .claim = .of(true, opened), .changes = &.{.forget}, .write = .derive },
        .{ .claim = .of(false, null), .changes = &.{ .forget, stated }, .write = .derive },
        .{ .claim = .of(true, opened), .changes = &.{ .forget, derived }, .write = .{ .set = opened } },
        .{ .claim = .of(true, null), .changes = &.{ derived, stated }, .write = .{ .set = .idle } },
        .{ .claim = .of(true, opened), .changes = &.{.check}, .write = .derive },
        .{ .claim = .of(true, opened), .changes = &.{ .check, stated, derived }, .write = .keep },
        .{ .claim = .of(true, opened), .changes = &.{ .check, .{ .derived = .idle } }, .write = .{ .set = .idle } },
        .{ .claim = .of(true, null), .changes = &.{.check}, .write = .derive },
    };
    var claims: [cases.len]Claim = undefined;
    for (cases, &claims) |case, *claim| {
        claim.* = case.claim;
        for (case.changes) |change| claim.* = claim.after(change);
    }
    var places: [cases.len]usize = undefined;
    const unfolded = Claim.unfolded(&claims, &places);
    var expected: usize = 0;
    for (cases, 0..) |case, at| if (case.write == .derive) {
        try std.testing.expectEqual(at, places[expected]);
        expected += 1;
    };
    try std.testing.expectEqual(expected, unfolded);
    for (cases) |case| {
        var claim = case.claim;
        for (case.changes) |change| claim = claim.after(change);
        try std.testing.expectEqual(case.write, claim.write());
    }
}

test "every head survives its encoding, and bytes of another version or shape are not a head" {
    var heads = [_]Head{ Head.idle, openHead(), transition(openHead(), .{ .resolved = .{ .operation = 40, .code = .tool_proposals } }), transition(openHead(), .{ .resolved = .{ .operation = 40, .code = null } }) };
    heads[1].turn.?.facts.continues = true;
    heads[1].turn.?.facts.selected = true;
    heads[2].turn.?.facts.current = null;
    for (heads) |head| {
        const bytes = encoding.encode(head);
        try std.testing.expectEqual(@as(?Head, head), encoding.decode(bytes.slice()));
    }
    try std.testing.expectEqualSlices(u8, &encoding.idle_bytes, encoding.encode(Head.idle).slice());
    try std.testing.expectEqual(@as(?Head, null), encoding.decode(&.{}));
    try std.testing.expectEqual(@as(?Head, null), encoding.decode(&.{ 0, 0 }));
    try std.testing.expectEqual(@as(?Head, null), encoding.decode(&.{ encoding.version, 1 }));
    var bad = encoding.encode(openHead());
    bad.buffer[2] = 200;
    try std.testing.expectEqual(@as(?Head, null), encoding.decode(bad.slice()));
}
