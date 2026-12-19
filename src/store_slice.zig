const std = @import("std");
const Id = @import("change_ring.zig").Id;

pub const max_count = 16;

pub fn home(ref: *const Id, count: u8) u8 {
    if (count == 1) return 0;
    var hash: u64 = 0xcbf29ce484222325;
    for (ref) |byte| {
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
