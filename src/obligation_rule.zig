const std = @import("std");
const session_id = @import("session_id.zig");

pub const Ref = [session_id.bytes]u8;

pub const max_chains = 4;

pub const Facts = struct {
    open_turn: ?u64 = null,
    queued_input: ?u64 = null,
    owed_message: ?u64 = null,
    child: ?u64 = null,
};

pub fn since(facts: Facts) ?u64 {
    var found = earlier(facts.open_turn, facts.queued_input);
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

const admitted: Facts = .{ .open_turn = 70, .queued_input = 90 };

test "a Session owes work from the earliest time any of its own facts and its children state" {
    try std.testing.expectEqual(@as(?u64, null), since(.{}));
    try std.testing.expectEqual(@as(?u64, 70), since(admitted));
    const cases = [_]Facts{
        .{ .open_turn = 70, .queued_input = 90, .child = 50 },
        .{ .open_turn = 70, .owed_message = 50 },
        .{ .child = 50, .queued_input = 70 },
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
