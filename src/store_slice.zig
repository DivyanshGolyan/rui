const std = @import("std");
const Id = @import("change_ring.zig").Id;

pub const max_count = 16;

pub const Home = struct {
    index: u8,
    count: u8,

    pub fn owns(target: Home, id: *const Id) bool {
        return home(id, target.count) == target.index;
    }
};

pub fn home(ref: *const Id, count: u8) u8 {
    return homeOfKey(ref, count);
}

pub fn homeOfKey(key: []const u8, count: u8) u8 {
    if (count == 1) return 0;
    var hash: u64 = 0xcbf29ce484222325;
    for (key) |byte| {
        hash ^= byte;
        hash *%= 0x100000001b3;
    }
    return @intCast(hash % count);
}

test "a Session's home is a fixed hash of its six bytes, and one lane homes every Session" {
    const refs = [_]Id{ "aaaaaa".*, "3r6x89".*, "zzzzzz".*, "000001".* };
    const twos = [_]u8{ 1, 1, 1, 0 };
    const threes = [_]u8{ 0, 0, 1, 0 };
    for (&refs, twos, threes) |*ref, two, three| {
        try std.testing.expectEqual(0, home(ref, 1));
        try std.testing.expectEqual(two, home(ref, 2));
        try std.testing.expectEqual(three, home(ref, 3));
    }
}

test "homeOfKey is always below count, one lane homes every key, and a key keeps its lane" {
    const keys = [_][]const u8{ "", "k", "idem-key-1", "idem-key-2", "a much longer command key value" };
    for (keys) |key| {
        try std.testing.expectEqual(0, homeOfKey(key, 1));
        for ([_]u8{ 2, 3, 4, 16 }) |count| {
            const lane = homeOfKey(key, count);
            try std.testing.expect(lane < count);
            try std.testing.expectEqual(lane, homeOfKey(key, count));
        }
    }
    const ref = "3r6x89".*;
    for ([_]u8{ 2, 3, 4, 16 }) |count| {
        try std.testing.expectEqual(home(&ref, count), homeOfKey(&ref, count));
    }
}
