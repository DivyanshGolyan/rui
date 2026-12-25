const std = @import("std");
const ready_set = @import("ready_set.zig");
const retry_policy = @import("retry_policy.zig");
const tool_record = @import("tool_record.zig");
const turn_policy = @import("turn_policy.zig");

pub const Session = struct {
    provider: ?ready_set.Bucket,
    importing: bool,
    queued: ?u64,
    turn: ?Turn,
};

pub const Turn = struct {
    operation: u64,
    continues: bool,
    selected: bool,
    retry_start: bool,
    responded: bool,
    current: ?Current,
};

pub const Current = struct {
    own: bool,
    resolution: Resolution,
    retry_due_at_ms: ?u64,
    attempt_ordinal: u64,
    proposals: u64,
    calls: u64,
    unanswered: u64,
    unbound: u64,
};

pub const Resolution = union(enum) {
    unresolved,
    resolved: ?turn_policy.Resolution,
};

pub const Stops = struct {
    selected: bool,
    direct: bool,

    fn reach(stops: Stops) bool {
        return stops.selected or stops.direct;
    }
};

pub const Call = struct {
    action: u64,
    arguments_gone: bool,
    runner: tool_record.Runner,
    background: bool,
    turn_open: bool,
    stops: Stops,
    waits: bool,
};

pub const Approval = struct {
    action: u64,
    approval_position: u64,
    background: bool,
    turn_open: bool,
    current: bool,
    stops: Stops,
    said: ?u64,
};

pub fn laneOf(runner: tool_record.Runner) ?ready_set.Lane {
    return switch (runner) {
        .core => .core,
        .mcp => .mcp,
        .bash => .bash,
        .provider, .app, .imported => null,
        .read_image, .github_pr_watch, .timer => .local,
    };
}

pub const Work = struct {
    actions: std.enums.EnumArray(ready_set.Lane, ?ready_set.Action) = .initFill(null),
    declined: ?u64 = null,

    pub fn addCall(work: *Work, call: Call) void {
        if (!(call.turn_open or call.background) or call.stops.reach()) return;
        const lane = laneOf(call.runner) orelse return;
        if (lane == .core and call.waits) return;
        const found: ready_set.Action = .{ .key = call.action, .gone = call.arguments_gone };
        const kept = work.actions.getPtr(lane);
        if (kept.*) |held| if (!earlier(found, held)) return;
        kept.* = found;
    }

    pub fn addApproval(work: *Work, approval: Approval) void {
        if (!((approval.turn_open and approval.current) or approval.background) or approval.stops.reach()) return;
        const said = approval.said orelse return;
        if (said <= approval.approval_position) return;
        if (work.declined) |held| if (held <= approval.action) return;
        work.declined = approval.action;
    }

    fn earlier(found: ready_set.Action, held: ready_set.Action) bool {
        if (found.key != held.key) return found.key < held.key;
        return !found.gone and held.gone;
    }
};

pub const Bound = struct {
    work: Work = .{},
    count: u64 = 0,
    whole: bool = true,

    pub fn add(bound: *Bound, action: u64, runner: tool_record.Runner, authorized: bool) void {
        bound.count += 1;
        if (!authorized) return;
        if (laneOf(runner) == .core) {
            bound.whole = false;
            return;
        }
        bound.work.addCall(.{ .action = action, .arguments_gone = false, .runner = runner, .background = false, .turn_open = true, .stops = .{ .selected = false, .direct = false }, .waits = false });
    }

    pub fn handed(bound: Bound, unattempted: u64, turn: ?Turn) ?Work {
        if (bound.count == 0 or !bound.whole or bound.count != unattempted) return null;
        const open = turn orelse return null;
        if (open.selected) return null;
        return bound.work;
    }
};

pub fn readiness(session: Session, work: Work) ready_set.Readiness {
    var out: ready_set.Readiness = .{ .provider = session.provider };
    const waiting = session.queued;
    const turn = session.turn orelse {
        if (!session.importing) out.message = waiting;
        out.actions = work.actions;
        out.declined = work.declined;
        return out;
    };
    if (!session.importing and takesInput(turn)) {
        out.message = waiting;
        out.open_turn_message = waiting;
    }
    const blocked = turn.selected or session.importing or (waiting != null and takesLaterInput(turn));
    if (turn.continues and !blocked) out.continuation = turn.operation;
    out.actions = work.actions;
    out.declined = work.declined;
    if (turn.current) |current| if (current.resolution == .unresolved) {
        out.retrying = current.retry_due_at_ms != null;
        if (current.retry_due_at_ms) |due| if (!session.importing and !retry_policy.isFinal(current.attempt_ordinal)) {
            out.retry_open = .{ .operation = turn.operation, .due_at_ms = due };
        };
    };
    return out;
}

fn takesLaterInput(turn: Turn) bool {
    return !(turn.retry_start and turn.continues and !turn.responded);
}

fn takesInput(turn: Turn) bool {
    const current = turn.current orelse return false;
    return current.own and takesLaterInput(turn) and continuesWithInput(current);
}

pub fn continuesWithoutInput(current: Current) bool {
    return continuesIn(current, &turn_policy.continues_without_input);
}

fn continuesWithInput(current: Current) bool {
    return continuesIn(current, &turn_policy.continues_with_input);
}

fn continuesIn(current: Current, comptime codes: []const turn_policy.Resolution) bool {
    const code = switch (current.resolution) {
        .unresolved => return false,
        .resolved => |code| code orelse return false,
    };
    if (turn_policy.contains(codes, code)) return true;
    return code == .tool_proposals and current.proposals != 0 and current.calls == current.proposals and current.unanswered == 0;
}

pub fn consistent(turn: Turn) bool {
    const current = turn.current orelse return true;
    if (!current.own) return false;
    if (turn.continues != continuesIn(current, &turn_policy.continues_without_input)) return false;
    const proposed = switch (current.resolution) {
        .unresolved => false,
        .resolved => |code| code == .tool_proposals,
    };
    return !proposed or (current.proposals != 0 and current.calls == current.proposals and current.unbound == 0);
}

const idle: Session = .{ .provider = 0, .importing = false, .queued = 7, .turn = null };

fn openTurn(resolution: Resolution) Turn {
    return .{
        .operation = 40,
        .continues = false,
        .selected = false,
        .retry_start = false,
        .responded = true,
        .current = .{ .own = true, .resolution = resolution, .retry_due_at_ms = null, .attempt_ordinal = 1, .proposals = 0, .calls = 0, .unanswered = 0, .unbound = 0 },
    };
}

fn withTurn(turn: Turn) Session {
    var session = idle;
    session.turn = turn;
    return session;
}

const no_stops: Stops = .{ .selected = false, .direct = false };

fn readyCall(action: u64, runner: tool_record.Runner) Call {
    return .{ .action = action, .arguments_gone = false, .runner = runner, .background = false, .turn_open = true, .stops = no_stops, .waits = false };
}

fn pendingApproval(action: u64) Approval {
    return .{ .action = action, .approval_position = 10, .background = false, .turn_open = true, .current = true, .stops = no_stops, .said = 11 };
}

test "queued input is a message without an open Turn, and an open Turn takes it only once its current Operation continues with input" {
    const free = readiness(idle, .{});
    try std.testing.expectEqual(@as(?u64, 7), free.message);
    try std.testing.expectEqual(@as(?u64, null), free.open_turn_message);
    for (turn_policy.continues_with_input) |code| {
        const taking = readiness(withTurn(openTurn(.{ .resolved = code })), .{});
        try std.testing.expectEqual(@as(?u64, 7), taking.message);
        try std.testing.expectEqual(@as(?u64, 7), taking.open_turn_message);
    }
    for ([_]Resolution{ .unresolved, .{ .resolved = null }, .{ .resolved = .tool_proposals } }) |resolution| {
        const busy = readiness(withTurn(openTurn(resolution)), .{});
        try std.testing.expectEqual(@as(?u64, null), busy.message);
        try std.testing.expectEqual(@as(?u64, null), busy.open_turn_message);
    }
    var foreign = openTurn(.{ .resolved = .answer });
    foreign.current.?.own = false;
    try std.testing.expectEqual(@as(?u64, null), readiness(withTurn(foreign), .{}).message);
    var missing = openTurn(.{ .resolved = .answer });
    missing.current = null;
    try std.testing.expectEqual(@as(?u64, null), readiness(withTurn(missing), .{}).message);
}

test "tool proposals continue with input only when every proposal has a call and each call was rejected or answered" {
    const cases = [_]struct { proposals: u64, calls: u64, unanswered: u64, takes: bool }{
        .{ .proposals = 2, .calls = 2, .unanswered = 0, .takes = true },
        .{ .proposals = 0, .calls = 0, .unanswered = 0, .takes = false },
        .{ .proposals = 2, .calls = 3, .unanswered = 0, .takes = false },
        .{ .proposals = 2, .calls = 2, .unanswered = 1, .takes = false },
    };
    for (cases) |case| {
        var turn = openTurn(.{ .resolved = .tool_proposals });
        turn.current.?.proposals = case.proposals;
        turn.current.?.calls = case.calls;
        turn.current.?.unanswered = case.unanswered;
        try std.testing.expectEqual(case.takes, readiness(withTurn(turn), .{}).open_turn_message != null);
    }
}

test "an open Turn's facts agree when its marker names exactly an Operation that continues without input, and proposals are whole" {
    const Calls = struct { proposals: u64, calls: u64, unanswered: u64, unbound: u64 };
    const answered: Calls = .{ .proposals = 2, .calls = 2, .unanswered = 0, .unbound = 0 };
    const running: Calls = .{ .proposals = 2, .calls = 2, .unanswered = 1, .unbound = 0 };
    const no_proposals: Calls = .{ .proposals = 0, .calls = 0, .unanswered = 0, .unbound = 0 };
    const extra_call: Calls = .{ .proposals = 2, .calls = 3, .unanswered = 0, .unbound = 0 };
    const missing_call: Calls = .{ .proposals = 2, .calls = 1, .unanswered = 1, .unbound = 1 };
    const missing_action: Calls = .{ .proposals = 2, .calls = 2, .unanswered = 1, .unbound = 1 };
    const Case = struct { resolution: Resolution, calls: Calls = no_proposals, marked: ?bool };
    const cases = [_]Case{
        .{ .resolution = .unresolved, .marked = false },
        .{ .resolution = .{ .resolved = null }, .marked = false },
        .{ .resolution = .{ .resolved = .answer }, .marked = true },
        .{ .resolution = .{ .resolved = .compacted }, .marked = true },
        .{ .resolution = .{ .resolved = .context_overflow }, .marked = true },
        .{ .resolution = .{ .resolved = .interrupted }, .marked = false },
        .{ .resolution = .{ .resolved = .tool_proposals }, .calls = answered, .marked = true },
        .{ .resolution = .{ .resolved = .tool_proposals }, .calls = running, .marked = false },
        .{ .resolution = .{ .resolved = .tool_proposals }, .calls = no_proposals, .marked = null },
        .{ .resolution = .{ .resolved = .tool_proposals }, .calls = extra_call, .marked = null },
        .{ .resolution = .{ .resolved = .tool_proposals }, .calls = missing_call, .marked = null },
        .{ .resolution = .{ .resolved = .tool_proposals }, .calls = missing_action, .marked = null },
    };
    for (cases) |case| for ([_]bool{ false, true }) |continues| {
        var turn = openTurn(case.resolution);
        turn.continues = continues;
        turn.current.?.proposals = case.calls.proposals;
        turn.current.?.calls = case.calls.calls;
        turn.current.?.unanswered = case.calls.unanswered;
        turn.current.?.unbound = case.calls.unbound;
        const agrees = if (case.marked) |marked| marked == continues else false;
        try std.testing.expectEqual(agrees, consistent(turn));
        var foreign = turn;
        foreign.current.?.own = false;
        try std.testing.expect(!consistent(foreign));
        var missing = turn;
        missing.current = null;
        try std.testing.expect(consistent(missing));
    };
}

test "an unsealed import holds queued input back and keeps every Action" {
    var importing = withTurn(openTurn(.{ .resolved = .answer }));
    importing.importing = true;
    var work: Work = .{};
    work.addCall(readyCall(5, .bash));
    work.addApproval(pendingApproval(6));
    const held = readiness(importing, work);
    try std.testing.expectEqual(@as(?u64, null), held.message);
    try std.testing.expectEqual(@as(?u64, null), held.open_turn_message);
    try std.testing.expect(held.actions.get(.bash) != null);
    try std.testing.expectEqual(@as(?u64, 6), held.declined);
    importing.turn = null;
    try std.testing.expectEqual(@as(?u64, null), readiness(importing, work).message);
}

test "a continuation waits for no stop of its Turn, no import and no input the Turn would take" {
    var base = openTurn(.unresolved);
    base.continues = true;
    var quiet = withTurn(base);
    quiet.queued = null;
    try std.testing.expectEqual(@as(?u64, 40), readiness(quiet, .{}).continuation);
    var selected = quiet;
    selected.turn.?.selected = true;
    try std.testing.expectEqual(@as(?u64, null), readiness(selected, .{}).continuation);
    var importing = quiet;
    importing.importing = true;
    try std.testing.expectEqual(@as(?u64, null), readiness(importing, .{}).continuation);
    var waiting = quiet;
    waiting.queued = 7;
    try std.testing.expectEqual(@as(?u64, null), readiness(waiting, .{}).continuation);
}

test "a retry Turn that opened on compaction owes its first response before any input" {
    var turn = openTurn(.{ .resolved = .compacted });
    turn.continues = true;
    turn.retry_start = true;
    turn.responded = false;
    const owing = readiness(withTurn(turn), .{});
    try std.testing.expectEqual(@as(?u64, null), owing.message);
    try std.testing.expectEqual(@as(?u64, 40), owing.continuation);
    turn.responded = true;
    const answered = readiness(withTurn(turn), .{});
    try std.testing.expectEqual(@as(?u64, 7), answered.message);
    try std.testing.expectEqual(@as(?u64, null), answered.continuation);
}

test "an unresolved current Operation retries, and waits for a scheduled retry while attempts remain" {
    const cases = [_]struct { resolution: Resolution, due: ?u64, attempt: u64, retrying: bool, waiting: bool }{
        .{ .resolution = .unresolved, .due = 0, .attempt = 1, .retrying = true, .waiting = false },
        .{ .resolution = .unresolved, .due = 900, .attempt = 1, .retrying = true, .waiting = true },
        .{ .resolution = .unresolved, .due = 900, .attempt = retry_policy.maximum_attempts, .retrying = true, .waiting = false },
        .{ .resolution = .unresolved, .due = null, .attempt = 1, .retrying = false, .waiting = false },
        .{ .resolution = .{ .resolved = .answer }, .due = 900, .attempt = 1, .retrying = false, .waiting = false },
    };
    for (cases) |case| {
        var turn = openTurn(case.resolution);
        turn.current.?.retry_due_at_ms = case.due;
        turn.current.?.attempt_ordinal = case.attempt;
        const found = readiness(withTurn(turn), .{});
        try std.testing.expectEqual(case.retrying, found.retrying);
        try std.testing.expectEqual(case.waiting, if (found.retry_open) |wait| wait.due_at_ms > 0 else false);
    }
    var foreign = openTurn(.unresolved);
    foreign.current.?.own = false;
    foreign.current.?.retry_due_at_ms = 0;
    try std.testing.expect(readiness(withTurn(foreign), .{}).retrying);
}

test "each runner's calls take its lane, oldest first, and a stop_action waits for its targets" {
    var work: Work = .{};
    for (std.enums.values(tool_record.Runner), 1..) |runner, action| work.addCall(readyCall(100 - action, runner));
    for (std.enums.values(tool_record.Runner), 1..) |runner, action| work.addCall(readyCall(200 + action, runner));
    try std.testing.expectEqual(@as(u64, 100 - 4), work.actions.get(.core).?.key);
    try std.testing.expectEqual(@as(u64, 100 - 5), work.actions.get(.mcp).?.key);
    try std.testing.expectEqual(@as(u64, 100 - 1), work.actions.get(.bash).?.key);
    try std.testing.expectEqual(@as(u64, 100 - 8), work.actions.get(.local).?.key);
    var waiting = readyCall(3, .core);
    waiting.waits = true;
    work.addCall(waiting);
    try std.testing.expectEqual(@as(u64, 100 - 4), work.actions.get(.core).?.key);
    var gone = readyCall(2, .mcp);
    gone.arguments_gone = true;
    work.addCall(gone);
    try std.testing.expectEqual(ready_set.Action{ .key = 2, .gone = true }, work.actions.get(.mcp).?);
}

test "a call runs while its Turn is open or it was backgrounded, and no stop reaches it" {
    const reaching = [_]Stops{
        .{ .selected = true, .direct = false },
        .{ .selected = false, .direct = true },
    };
    for (reaching) |stops| {
        var stopped = readyCall(5, .bash);
        stopped.stops = stops;
        var work: Work = .{};
        work.addCall(stopped);
        try std.testing.expectEqual(@as(?ready_set.Action, null), work.actions.get(.bash));
    }
    const later = readyCall(5, .bash);
    var closed = readyCall(6, .bash);
    closed.turn_open = false;
    var background = readyCall(7, .bash);
    background.turn_open = false;
    background.background = true;
    var work: Work = .{};
    work.addCall(closed);
    work.addCall(background);
    try std.testing.expectEqual(@as(u64, 7), work.actions.get(.bash).?.key);
    work.addCall(later);
    try std.testing.expectEqual(@as(u64, 5), work.actions.get(.bash).?.key);
}

test "a later person or peer Message declines an approval of the current Operation or of a backgrounded Action" {
    var work: Work = .{};
    var unsaid = pendingApproval(3);
    unsaid.said = null;
    var earlier_message = pendingApproval(4);
    earlier_message.said = 10;
    var old_operation = pendingApproval(5);
    old_operation.current = false;
    var closed = pendingApproval(6);
    closed.turn_open = false;
    var stopped = pendingApproval(7);
    stopped.stops.direct = true;
    for ([_]Approval{ unsaid, earlier_message, old_operation, closed, stopped }) |pending| work.addApproval(pending);
    try std.testing.expectEqual(@as(?u64, null), work.declined);
    var background = pendingApproval(9);
    background.turn_open = false;
    background.current = false;
    background.background = true;
    work.addApproval(background);
    work.addApproval(pendingApproval(8));
    try std.testing.expectEqual(@as(?u64, 8), work.declined);
}

test "a commit hands over the Actions it bound only when they are every unattempted Action of an open, unselected Turn and none runs in the core lane" {
    var bash_and_mcp: Work = .{};
    bash_and_mcp.actions.set(.bash, .{ .key = 40, .gone = false });
    bash_and_mcp.actions.set(.mcp, .{ .key = 42, .gone = false });
    const Bind = struct { action: u64, runner: tool_record.Runner, authorized: bool };
    const Case = struct { binds: []const Bind, unattempted: u64, turn: ?Turn, handed: ?Work };
    const open = openTurn(.{ .resolved = .tool_proposals });
    var selected = open;
    selected.selected = true;
    const both: []const Bind = &.{ .{ .action = 41, .runner = .bash, .authorized = true }, .{ .action = 40, .runner = .bash, .authorized = true }, .{ .action = 42, .runner = .mcp, .authorized = true } };
    const cases = [_]Case{
        .{ .binds = both, .unattempted = 3, .turn = open, .handed = bash_and_mcp },
        .{ .binds = both ++ &[_]Bind{.{ .action = 43, .runner = .bash, .authorized = false }}, .unattempted = 4, .turn = open, .handed = bash_and_mcp },
        .{ .binds = &.{.{ .action = 43, .runner = .bash, .authorized = false }}, .unattempted = 1, .turn = open, .handed = .{} },
        .{ .binds = &.{.{ .action = 44, .runner = .app, .authorized = true }}, .unattempted = 1, .turn = open, .handed = .{} },
        .{ .binds = both, .unattempted = 4, .turn = open, .handed = null },
        .{ .binds = both, .unattempted = 3, .turn = selected, .handed = null },
        .{ .binds = both, .unattempted = 3, .turn = null, .handed = null },
        .{ .binds = &.{.{ .action = 45, .runner = .core, .authorized = true }}, .unattempted = 1, .turn = open, .handed = null },
        .{ .binds = &.{.{ .action = 45, .runner = .core, .authorized = false }}, .unattempted = 1, .turn = open, .handed = .{} },
        .{ .binds = &.{}, .unattempted = 0, .turn = open, .handed = null },
    };
    for (cases) |case| {
        var bound: Bound = .{};
        for (case.binds) |bind| bound.add(bind.action, bind.runner, bind.authorized);
        try std.testing.expectEqual(case.handed, bound.handed(case.unattempted, case.turn));
    }
}
