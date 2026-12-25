const std = @import("std");
const Id = @import("../change_ring.zig").Id;

pub const WriteOwners = struct {
    pub const max_owned = 16;

    owned: [max_owned]Id = undefined,
    count: u8 = 0,
    cohort: ?Cohort = null,
    fixture: bool = false,

    pub const Cohort = struct {
        context: *const anyopaque,
        holds: *const fn (context: *const anyopaque, ref: *const Id) bool,
    };

    pub const Event = union(enum) {
        created: *const Id,
        discovered: *const Id,
        reset,
    };

    pub fn init(owner: Owner) WriteOwners {
        return switch (owner) {
            .session => |ref| first: {
                var owners: WriteOwners = .{ .count = 1 };
                owners.owned[0] = ref;
                break :first owners;
            },
            .host => .{},
            .fixture => .{ .fixture = true },
        };
    }

    pub fn on(owners: *WriteOwners, event: Event) void {
        switch (event) {
            .created, .discovered => |ref| {
                for (owners.owned[0..owners.count]) |*known| if (std.mem.eql(u8, known, ref)) return;
                if (owners.count == max_owned) @panic("write owners hold at most max_owned Sessions");
                owners.owned[owners.count] = ref.*;
                owners.count += 1;
            },
            .reset => owners.* = .{},
        }
    }

    fn owns(owners: *const WriteOwners, ref: *const Id) bool {
        for (owners.owned[0..owners.count]) |*known| if (std.mem.eql(u8, known, ref)) return true;
        if (owners.cohort) |cohort| return cohort.holds(cohort.context, ref);
        return false;
    }

    pub fn admits(owners: *const WriteOwners, ref: *const Id) bool {
        return owners.fixture or owners.owns(ref);
    }
};

pub const Owner = union(enum) {
    host,
    session: Id,
    fixture,
};

test "write owners admit the Sessions they own and those held by their cohort" {
    const a: Id = "aaaaaa".*;
    const b: Id = "bbbbbb".*;
    const c: Id = "cccccc".*;
    var owners: WriteOwners = .{};
    try std.testing.expect(!owners.admits(&a));
    owners = .init(.{ .session = a });
    owners.on(.{ .created = &a });
    try std.testing.expectEqual(1, owners.count);
    try std.testing.expect(owners.admits(&a) and !owners.admits(&b));
    const Members = struct {
        fn holds(_: *const anyopaque, ref: *const Id) bool {
            return ref[0] == 'b';
        }
    };
    owners.on(.{ .discovered = &b });
    try std.testing.expect(owners.admits(&b) and !owners.admits(&c));
    owners = .{ .cohort = .{ .context = &owners, .holds = Members.holds } };
    try std.testing.expect(owners.admits(&b) and !owners.admits(&c));
    owners.on(.reset);
    try std.testing.expect(!owners.admits(&a));
}
