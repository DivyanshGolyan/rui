const std = @import("std");
const session_id = @import("session_id.zig");

pub const Ref = [session_id.bytes]u8;

pub const max_chains = 4;

pub const Facts = struct {
    open_turn: ?u64 = null,
    queued_input: ?u64 = null,
    publication: ?u64 = null,
    owed_message: ?u64 = null,
    child: ?u64 = null,
};

pub fn since(facts: Facts) ?u64 {
    var found = earlier(facts.open_turn, facts.queued_input);
    found = earlier(found, facts.publication);
    found = earlier(found, facts.owed_message);
    return earlier(found, facts.child);
}

pub fn differs(decided: ?u64, saved: ?u64) bool {
    const held = saved orelse return decided != null;
    const found = decided orelse return true;
    return found != held;
}

fn earlier(one: ?u64, two: ?u64) ?u64 {
    const left = one orelse return two;
    const right = two orelse return left;
    return @min(left, right);
}

pub const Chain = struct {
    at: ?Ref,
    kept: Ref,
    keep_for: u64,
    steps: u64,

    pub fn start(ref: Ref) Chain {
        return .{ .at = ref, .kept = ref, .keep_for = 1, .steps = 0 };
    }

    pub fn up(chain: *Chain, parent: ?Ref) error{SessionCycle}!void {
        const next = parent orelse {
            chain.at = null;
            return;
        };
        if (std.mem.eql(u8, &next, &chain.kept)) return error.SessionCycle;
        chain.steps += 1;
        if (chain.steps == chain.keep_for) {
            chain.kept = next;
            chain.keep_for *= 2;
            chain.steps = 0;
        }
        chain.at = next;
    }
};

const admitted: Facts = .{ .open_turn = 70, .queued_input = 90 };

test "a Session owes work from the earliest time any of its own facts and its children state" {
    try std.testing.expectEqual(@as(?u64, null), since(.{}));
    try std.testing.expectEqual(@as(?u64, 70), since(admitted));
    const cases = [_]Facts{
        .{ .open_turn = 70, .queued_input = 90, .publication = 50 },
        .{ .open_turn = 70, .owed_message = 50 },
        .{ .child = 50, .queued_input = 70 },
        .{ .publication = 50 },
    };
    for (cases) |facts| try std.testing.expectEqual(@as(?u64, 50), since(facts));
    try std.testing.expectEqual(@as(?u64, 1), since(.{ .child = 1 }));
}

test "a decided time differs from the saved one exactly when the row would change" {
    try std.testing.expect(!differs(null, null));
    try std.testing.expect(!differs(70, 70));
    try std.testing.expect(differs(70, null));
    try std.testing.expect(differs(null, 70));
    try std.testing.expect(differs(70, 90));
}

fn named(byte: u64) Ref {
    return @splat(@intCast(byte % 251));
}

fn placeOf(chain: Chain) ?u8 {
    const at = chain.at orelse return null;
    return at[0];
}

test "a chain of parents ends at a root and at a gone parent, and holds no depth of its own" {
    var rooted: Chain = .start(named(1));
    try rooted.up(named(2));
    try std.testing.expectEqual(@as(?u8, 2), placeOf(rooted));
    try rooted.up(null);
    try std.testing.expectEqual(@as(?u8, null), placeOf(rooted));

    var deep: Chain = .start(named(0));
    for (1..200) |step| try deep.up(named(step));
    try std.testing.expectEqual(@as(?u8, 199), placeOf(deep));
}

test "a chain that reaches a Session it reached before is a cycle, found in steps the cycle bounds" {
    for ([_]u64{ 2, 3, 7, 40 }) |length| {
        var cycling: Chain = .start(named(0));
        var step: u64 = 1;
        const found = while (step < 8 * length) : (step += 1) {
            cycling.up(named(step % length)) catch break true;
        } else false;
        try std.testing.expect(found);
        try std.testing.expect(step <= 3 * length);
    }
}

test "two changed Sessions walk their own chains, so reaching one Session from both is ordinary" {
    var left: Chain = .start(named(1));
    var right: Chain = .start(named(2));
    try left.up(named(3));
    try right.up(named(3));
    try std.testing.expectEqual(@as(?u8, 3), placeOf(left));
    try std.testing.expectEqual(@as(?u8, 3), placeOf(right));
    try left.up(null);
    try right.up(null);
    try std.testing.expectEqual(@as(?u8, null), placeOf(left));
    try std.testing.expectEqual(@as(?u8, null), placeOf(right));
}
