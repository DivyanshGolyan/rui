//! The running Host's process id as the overview last found it, remembered per Host start so each start is looked up
//! once. Runtime bookkeeping beside the Host facts, not a person's choice.
const std = @import("std");

const Self = @This();

sampled: ?struct { started_at: u64, pid: i32 } = null,

/// The process id of the Host that started at `started_at`, asking `lookup.pid()` only when that start is new; a
/// failed lookup is asked again next time. No start means no Host runs, which forgets the last one.
pub fn of(self: *Self, started_at: ?u64, lookup: anytype) ?i32 {
    const at = started_at orelse {
        self.sampled = null;
        return null;
    };
    if (self.sampled) |held| if (held.started_at == at) return held.pid;
    self.sampled = null;
    const pid = lookup.pid() orelse return null;
    self.sampled = .{ .started_at = at, .pid = pid };
    return pid;
}

test "a Host start is looked up once, a failed lookup again, and no Host forgets it" {
    const Lookup = struct {
        calls: *usize,
        found: ?i32,
        fn pid(self: @This()) ?i32 {
            self.calls.* += 1;
            return self.found;
        }
    };
    var calls: usize = 0;
    var host: Self = .{};
    try std.testing.expectEqual(null, host.of(1, Lookup{ .calls = &calls, .found = null }));
    try std.testing.expectEqual(@as(?i32, 7), host.of(1, Lookup{ .calls = &calls, .found = 7 }));
    try std.testing.expectEqual(@as(?i32, 7), host.of(1, Lookup{ .calls = &calls, .found = 9 }));
    try std.testing.expectEqual(2, calls);
    try std.testing.expectEqual(@as(?i32, 9), host.of(2, Lookup{ .calls = &calls, .found = 9 }));
    try std.testing.expectEqual(null, host.of(null, Lookup{ .calls = &calls, .found = 9 }));
    try std.testing.expectEqual(3, calls);
    try std.testing.expectEqual(null, host.sampled);
}
