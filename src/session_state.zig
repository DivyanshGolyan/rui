const std = @import("std");
const session_head = @import("session_head.zig");

pub const Open = struct {
    turn_id: u64,
    call_id: u64,
    action_count: u64,

    pub const none: Open = .{ .turn_id = 0, .call_id = 0, .action_count = 0 };
};

pub fn openOf(head: session_head.Head) Open {
    const turn = head.turn orelse return .{ .turn_id = 0, .call_id = 0, .action_count = head.open_actions };
    const calling = if (turn.facts.current) |current| current.resolution == .unresolved else false;
    return .{ .turn_id = turn.id, .call_id = if (calling) turn.facts.operation else 0, .action_count = head.open_actions };
}

test "a Session's open Turn, model call and Action count come from its head" {
    const Turn = session_head.Turn;
    const unresolved: @import("readiness_rule.zig").Current = .{ .own = true, .resolution = .unresolved, .retry_due_at_ms = 0, .attempt_ordinal = 1, .proposals = 0, .calls = 0, .unanswered = 0, .unbound = 0 };
    var resolved = unresolved;
    resolved.resolution = .{ .resolved = .answer };
    const turn = struct {
        fn of(current: ?@import("readiness_rule.zig").Current) Turn {
            return .{ .id = 7, .first_admission = 3, .input_cutoff = 4, .facts = .{ .operation = 11, .continues = false, .selected = false, .retry_start = false, .responded = false, .current = current } };
        }
    }.of;
    const cases = [_]struct { head: session_head.Head, open: Open }{
        .{ .head = .idle, .open = .none },
        .{ .head = .{ .open_actions = 2 }, .open = .{ .turn_id = 0, .call_id = 0, .action_count = 2 } },
        .{ .head = .{ .turn = turn(null) }, .open = .{ .turn_id = 7, .call_id = 0, .action_count = 0 } },
        .{ .head = .{ .turn = turn(unresolved), .open_actions = 1 }, .open = .{ .turn_id = 7, .call_id = 11, .action_count = 1 } },
        .{ .head = .{ .turn = turn(resolved), .queue = .{ .first = 5, .last = 6 } }, .open = .{ .turn_id = 7, .call_id = 0, .action_count = 0 } },
    };
    for (cases) |case| try std.testing.expectEqual(case.open, openOf(case.head));
}
