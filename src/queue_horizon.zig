const std = @import("std");

const Self = @This();
through: u64 = 0,

pub fn attach(self: *Self, position: u64) bool {
    if (position <= self.through) return false;
    self.through = position;
    return true;
}

pub fn adopt(self: *Self, cutoff: u64) bool {
    if (cutoff < self.through) return false;
    self.through = cutoff;
    return true;
}

test "SUI-166 an aggregate is adopted only at or beyond what the attached rows and the held aggregate cover" {
    for ([_]u64{ 0, 1, 20, 40 }) |floor| for ([_]u64{ 0, 1, 20, 40 }) |cutoff| {
        var state: Self = .{};
        _ = state.attach(floor);
        try std.testing.expectEqual(cutoff >= floor, state.adopt(cutoff));
        if (cutoff >= floor) {
            try std.testing.expect(!state.attach(floor));
            try std.testing.expectEqual(floor + 1 > cutoff, state.attach(floor + 1));
        }
    };
    var state: Self = .{};
    try std.testing.expect(state.adopt(50));
    try std.testing.expect(!state.adopt(49));
    try std.testing.expect(state.adopt(51));
    try std.testing.expect(!state.attach(50));
    try std.testing.expect(state.attach(52));
    try std.testing.expect(!state.adopt(51));
    try std.testing.expect(state.adopt(52));
}
