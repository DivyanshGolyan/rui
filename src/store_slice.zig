const std = @import("std");
const Id = @import("change_ring.zig").Id;

pub const max_count = 16;
pub const Lane = u8;
pub const discovery_lane: Lane = 0;

pub const Slice = struct {
    index: Lane,
    count: u8,

    pub const whole: Slice = .{ .index = 0, .count = 1 };

    pub fn of(index: Lane, count: u8) Slice {
        std.debug.assert(count >= 1 and count <= max_count and index < count);
        return .{ .index = index, .count = count };
    }

    pub fn contains(slice: Slice, ref: *const Id) bool {
        return home(ref, slice.count) == slice.index;
    }
};

pub fn route(count: u8, owner: *const Id) Lane {
    return home(owner, count);
}

pub fn home(ref: *const Id, count: u8) Lane {
    if (count == 1) return 0;
    var hash: u64 = 0xcbf29ce484222325;
    for (ref) |byte| {
        hash ^= byte;
        hash *%= 0x100000001b3;
    }
    return @intCast(hash % count);
}

test "a Session's home is a fixed hash of its six bytes, and one slice holds every Session" {
    const refs = [_]Id{ "aaaaaa".*, "3r6x89".*, "zzzzzz".*, "000001".* };
    const twos = [_]u8{ 1, 1, 1, 0 };
    const threes = [_]u8{ 0, 0, 1, 0 };
    for (&refs, twos, threes) |*ref, two, three| {
        try std.testing.expectEqual(0, home(ref, 1));
        try std.testing.expectEqual(two, home(ref, 2));
        try std.testing.expectEqual(three, home(ref, 3));
        try std.testing.expect(Slice.whole.contains(ref));
        try std.testing.expect(Slice.of(two, 2).contains(ref));
        try std.testing.expect(!Slice.of(1 - two, 2).contains(ref));
    }
}

test "routing from the discovery lane reaches the owning slice at every lane count" {
    const refs = [_]Id{ "aaaaaa".*, "3r6x89".*, "zzzzzz".*, "000001".* };
    for (&refs) |*ref| {
        try std.testing.expectEqual(discovery_lane, route(1, ref));
        for (1..max_count + 1) |n| {
            const count: u8 = @intCast(n);
            try std.testing.expect(Slice.of(route(count, ref), count).contains(ref));
        }
    }
}
